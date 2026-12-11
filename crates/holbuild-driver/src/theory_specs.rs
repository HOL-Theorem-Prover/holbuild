mod export_hashes;
mod remote_ledger;

pub(crate) use export_hashes::ExportHashes;
use remote_ledger::Kind as LedgerEntry;
pub(crate) use remote_ledger::Ledger;

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use holbuild_core::{
    ActionSpec, BatchAction, BatchEdge, BatchSubmission, LibraryObject, ReleaseVersion,
    SpecDirective, SpecFileRole, SpecIdentity, SpecLoad, SpecOption, SpecOutput, SpecSwitch,
    SpecTheory, SpecToolchain, sha256_hex,
};

use crate::execution_options::{CheckpointMode, ExecutionOptions, PreloadMode};
use crate::files::write_atomic;
use crate::outputs::{TheoryPaths, load_stem};
use crate::plan::{Load, Node, Plan};
use crate::project::{GitDependency, Project, TacticTimeouts};
use crate::sources::{Kind, Source};
use crate::theory_manifest::TheoryManifest;
use holbuild_core::{CacheClient, CacheRead};

pub(crate) struct SpecExport<'a> {
    pub(crate) project: &'a Project,
    pub(crate) hol: &'a GitDependency,
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) keys: &'a [String],
    pub(crate) toolchain_key: &'a str,
    pub(crate) heap_runtime: &'a str,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) tactic_timeouts: &'a TacticTimeouts,
    pub(crate) allow_timeout_discrepancy: bool,
    pub(crate) named_targets: bool,
    check_targets: BTreeSet<usize>,
}

impl<'a> SpecExport<'a> {
    pub(crate) fn for_build(
        project: &'a Project,
        hol: &'a GitDependency,
        build: &crate::scheduler::Build<'a>,
        named_targets: bool,
    ) -> Self {
        Self {
            project,
            hol,
            plan: build.context.plan,
            keys: build.keys,
            toolchain_key: &build.toolchain.action_key,
            heap_runtime: build.context.heap_runtime,
            options: build.options,
            tactic_timeouts: build.tactic_timeouts,
            allow_timeout_discrepancy: build.cache_policy.allow_timeout_discrepancy,
            named_targets,
            check_targets: if build.check_only {
                check_targets(build.context.plan)
            } else {
                BTreeSet::new()
            },
        }
    }
}

impl SpecExport<'_> {
    pub(crate) fn check_export(kernel: crate::toolchain::Kernel, no_cache: bool) -> Result<()> {
        if matches!(kernel, crate::toolchain::Kernel::Tracing) {
            bail!(
                "action-spec: tracing-kernel actions key on the exact HOL executable and stay local"
            );
        }
        if no_cache {
            bail!(
                "action-spec: a remote action's result is its cache entry, so --no-cache can't apply"
            );
        }
        Ok(())
    }

    pub(crate) fn print(
        &self,
        cache: Option<&CacheClient>,
        upload_now: bool,
        probes: usize,
        quiet: bool,
    ) -> Result<()> {
        if upload_now {
            crate::project::require_online("upload action specs")?;
        }
        let cache = cache.context("action-spec needs a remote cache: pass --remote-cache URL")?;
        let include = self.uncached(cache, probes, quiet, &BTreeSet::new(), &BTreeSet::new())?;
        let directory = self.project.holbuild_dir().join("action-specs");
        print!(
            "{}",
            self.batch(
                &include,
                upload_now.then_some(SpecUpload {
                    cache,
                    width: probes,
                    ledger: None,
                    quiet
                }),
                &directory,
            )?
        );
        Ok(())
    }

    pub(crate) fn uncached(
        &self,
        cache: &CacheClient,
        probes: usize,
        quiet: bool,
        forced: &BTreeSet<String>,
        built_here: &BTreeSet<usize>,
    ) -> Result<BTreeSet<usize>> {
        let theories = self.unsettled(built_here)?;
        self.probe(cache, probes, quiet, forced, &theories)
    }

    fn probe(
        &self,
        cache: &CacheClient,
        probes: usize,
        quiet: bool,
        forced: &BTreeSet<String>,
        theories: &[usize],
    ) -> Result<BTreeSet<usize>> {
        if theories.is_empty() || std::env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
            return Ok(theories.iter().copied().collect());
        }
        let total = theories.len();
        if !quiet {
            eprintln!("checking remote cache: 0/{total} theories");
        }
        let include = select_indices(theories, probes, |index| {
            Ok(forced.contains(&self.keys[index]) || !self.cached(cache, index)?)
        })?;
        if !quiet {
            eprintln!("checking remote cache: {total}/{total} theories");
        }
        Ok(include)
    }

    pub(crate) fn with_deferred_cutoff(
        &self,
        cache: &CacheClient,
        probes: usize,
        quiet: bool,
        build: &crate::scheduler::Build<'_>,
        built_here: &BTreeSet<usize>,
    ) -> Result<(BTreeSet<usize>, BTreeSet<usize>)> {
        let theories = self.unsettled(built_here)?;
        let candidates: BTreeSet<_> = theories
            .iter()
            .copied()
            .filter(|&index| build.cutoff_candidate(index))
            .collect();
        let cone = self.dependent_cone(&candidates);
        let (held, outside): (Vec<_>, Vec<_>) = theories
            .into_iter()
            .partition(|&index| cone.contains(&index));
        let forced = BTreeSet::new();
        let mut missing = self.probe(cache, probes, quiet, &forced, &outside)?;
        let blocked = self.dependent_cone(&missing);
        let (wait, probe): (Vec<_>, Vec<_>) =
            held.into_iter().partition(|index| blocked.contains(index));
        missing.extend(wait);
        missing.extend(self.probe(cache, probes, quiet, &forced, &probe)?);
        let candidates = candidates.intersection(&missing).copied().collect();
        let defer = self.dependent_cone(&candidates);
        Ok(missing
            .into_iter()
            .partition(|index| !defer.contains(index)))
    }

    fn unsettled(&self, built_here: &BTreeSet<usize>) -> Result<Vec<usize>> {
        let mut theories = Vec::new();
        for (index, node) in self.plan.nodes.iter().enumerate() {
            if node.source.kind == Kind::TheoryScript {
                check_remote(node)?;
                if !built_here.contains(&index) {
                    theories.push(index);
                }
            }
        }
        Ok(theories)
    }

    pub(crate) fn dependent_cone(&self, seed: &BTreeSet<usize>) -> BTreeSet<usize> {
        let mut cone = seed.clone();
        for (index, node) in self.plan.nodes.iter().enumerate() {
            if node
                .dependencies()
                .iter()
                .any(|parent| cone.contains(parent))
            {
                cone.insert(index);
            }
        }
        cone
    }

    pub(crate) fn built_here(
        &self,
        build: &crate::scheduler::Build<'_>,
        probes: usize,
        forced: &BTreeSet<String>,
    ) -> Result<BTreeSet<usize>> {
        let candidates: Vec<_> = self
            .plan
            .nodes
            .iter()
            .enumerate()
            .filter(|(index, node)| {
                node.source.kind == Kind::TheoryScript
                    && !forced.contains(&self.keys[*index])
                    && !self.options.forces(node)
                    && !self.options.tracing.steps
            })
            .map(|(index, _)| index)
            .collect();
        select_indices(&candidates, probes, |index| {
            let node = &self.plan.nodes[index];
            Ok(build.built_here(index, self.check_targets.contains(&node.source_index())))
        })
    }

    pub(crate) fn missing_dependencies(
        &self,
        included: &BTreeSet<usize>,
        built_here: &BTreeSet<usize>,
        probes: usize,
        available: impl Fn(usize) -> Result<bool> + Sync,
    ) -> Result<BTreeSet<usize>> {
        let mut needed = vec![false; self.plan.nodes.len()];
        let mut candidates = Vec::new();
        for (index, node) in self.plan.nodes.iter().enumerate().rev() {
            if included.contains(&index) {
                needed[index] = true;
            } else if needed[index] && built_here.contains(&index) {
                candidates.push(index);
            }
            if needed[index] {
                for &parent in node.dependencies() {
                    needed[parent] = true;
                }
            }
        }
        select_indices(&candidates, probes, |index| Ok(!available(index)?))
    }

    pub(crate) fn available<C>(
        &self,
        cache: &CacheClient,
        ledger: &Ledger,
        index: usize,
        publish: C,
    ) -> Result<bool>
    where
        C: FnOnce() -> Result<bool>,
    {
        let key = &self.keys[index];
        if ledger.knows(LedgerEntry::Theory, key) {
            return Ok(true);
        }
        let found = self.cached(cache, index)? || publish()?;
        if found {
            ledger.learn(LedgerEntry::Theory, key);
        }
        Ok(found)
    }

    fn cached(&self, cache: &CacheClient, index: usize) -> Result<bool> {
        let key = &self.keys[index];
        let node = &self.plan.nodes[index];
        if self.options.forces(node)
            || self.options.tracing.steps
            || self.check_targets.contains(&node.source_index())
        {
            return Ok(false);
        }
        let timeout = self.budget(node).step;
        let policy = CacheRead::default();
        let Some(entry) = cache.get_action(key, policy, |entry| {
            TheoryManifest::parse(&entry.manifest, key).is_ok_and(|manifest| {
                self.allow_timeout_discrepancy
                    || timeout.is_none_or(|seconds| {
                        manifest
                            .metadata
                            .proof_timeout
                            .is_some_and(|built| built <= seconds)
                    })
            })
        })?
        else {
            return Ok(false);
        };
        Ok(cache.has_blobs(
            &entry,
            CacheRead {
                required: true,
                ..policy
            },
        )?)
    }

    pub(crate) fn prefetches(&self, index: usize) -> bool {
        self.plan.nodes[index].source.kind == Kind::TheoryScript && !self.check_only(index)
    }

    pub(crate) fn check_only(&self, index: usize) -> bool {
        self.check_targets
            .contains(&self.plan.nodes[index].source_index())
    }

    pub(crate) fn unpublished(
        &self,
        build: &crate::scheduler::Build<'_>,
        reused: &BTreeSet<usize>,
        probes: usize,
    ) -> Result<BTreeSet<usize>> {
        let theories: Vec<_> = reused
            .iter()
            .copied()
            .filter(|&index| self.prefetches(index))
            .collect();
        select_indices(&theories, probes, |index| {
            let key = &self.keys[index];
            match build.cache.require_remote(key) {
                Ok(available) => Ok(!available),
                Err(error) => {
                    eprintln!(
                        "holbuild: warning: could not publish remote cache entry {key}: {error:#}"
                    );
                    Ok(true)
                }
            }
        })
    }

    pub(crate) fn batch(
        &self,
        include: &BTreeSet<usize>,
        upload: Option<SpecUpload<'_>>,
        directory: &Path,
    ) -> Result<BatchSubmission> {
        let runtime = crate::runtime::action_identity()?;
        let mut batch = BatchSubmission::default();
        let mut files = BTreeMap::new();
        let mut hashes = ExportHashes::default();
        for &index in include {
            let node = &self.plan.nodes[index];
            let name = label(node.source);
            let key = self.keys[index].clone();
            let spec = self.theory(node, &key, &runtime, &mut files, &mut hashes)?;
            let text = spec.to_string();
            let digest = sha256_hex(&text);
            let path = directory.join(&digest);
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
        if let Some(upload) = upload {
            if let Some(ledger) = upload.ledger {
                self.record_cached_dependencies(include, ledger);
            }
            upload.send(&files, directory)?;
        }
        Ok(batch)
    }

    fn record_cached_dependencies(&self, include: &BTreeSet<usize>, ledger: &Ledger) {
        let mut needed = vec![false; self.plan.nodes.len()];
        for (index, node) in self.plan.nodes.iter().enumerate().rev() {
            if include.contains(&index) {
                needed[index] = true;
            } else if needed[index] && node.source.kind == Kind::TheoryScript {
                let key = &self.keys[index];
                if !ledger.knows(LedgerEntry::Theory, key) {
                    ledger.learn(LedgerEntry::Theory, key);
                }
            }
            if needed[index] {
                for &parent in node.dependencies() {
                    needed[parent] = true;
                }
            }
        }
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
        hashes: &mut ExportHashes,
    ) -> Result<ActionSpec> {
        let src = node.source;
        let action_text = self
            .plan
            .render_action_text(node, self.toolchain_key, self.keys);
        let name = label(src);
        let file = hashes.take_file(&src.path, &src.relative_path, files)?;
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
        for input in &node.staged_inputs {
            let relative = input
                .relative
                .as_ref()
                .context("extra input outside its package root")?;
            let file = hashes.take_file(&input.from, &relative.to_string_lossy(), files)?;
            if file.sha256 != input.sha256 {
                bail!(
                    "extra input files changed since the build was planned: {}",
                    input.from.display()
                );
            }
            directives.push(SpecDirective::File(SpecFileRole::Input, file));
        }
        let deps = self.plan.dependency_order(node);
        let serialization = SpecDependencies {
            project: self.project,
            plan: self.plan,
            keys: self.keys,
        };
        let mut deps_lines = serialization
            .dependencies(&deps, files, hashes)?
            .directives();
        deps_lines.extend(serialization.loads(node, false)?);
        self.bundle(deps_lines, &mut directives, files)?;
        self.outputs_and_options(node, &mut directives)?;
        Ok(ActionSpec {
            version: ReleaseVersion::CURRENT,
            runtime: runtime.to_owned(),
            toolchain: spec_toolchain(self.hol),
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

    fn outputs_and_options(&self, node: &Node<'_>, lines: &mut Vec<SpecDirective>) -> Result<()> {
        let paths = TheoryPaths::new(node);
        for (role, path) in [
            (SpecOutput::Sig, paths.sig),
            (SpecOutput::Sml, paths.sml),
            (SpecOutput::Dat, paths.dat),
        ] {
            lines.push(SpecDirective::Output(role, relative(self.project, &path)?));
        }
        lines.extend(
            node.extra_outputs
                .iter()
                .cloned()
                .map(|path| SpecDirective::Output(SpecOutput::Extra, path)),
        );
        let config = self.options;
        let budget = self.budget(node);
        let proof = config.proof_enabled(node);
        let trace = proof && config.tracing.steps;
        let check_only = self.check_targets.contains(&node.source_index());
        let checkpoint = !check_only && (config.all_checkpoints || node.target);
        lines.extend([
            switch(SpecSwitch::ProofSteps, proof),
            SpecDirective::Option(SpecOption::TacticTimeout(budget.step)),
            switch(SpecSwitch::NewIr, proof),
        ]);
        if budget.heavy != budget.step.map(|secs| secs * 2.0) && proof {
            lines.push(SpecDirective::Option(SpecOption::HeavyTacticTimeout(
                budget.heavy,
            )));
        }
        if checkpoint {
            lines.push(switch(SpecSwitch::CheckpointTarget, true));
        }
        if matches!(config.checkpoints, CheckpointMode::Skip) {
            lines.push(switch(SpecSwitch::SkipCheckpoints, true));
        }
        lines.extend(
            (config.preload == PreloadMode::Promote)
                .then(|| switch(SpecSwitch::PromotePreload, true)),
        );
        if check_only {
            lines.push(switch(SpecSwitch::CheckOnly, true));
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
        if !check_only
            && !trace
            && !((config.all_checkpoints || node.target) && theorem_checkpoints)
            && node.extra_outputs.is_empty()
            && !config.tracing.theories
            && config.kind != crate::execution_options::ExecutionKind::ReplOnFailure
            && std::env::var("HOLBUILD_PIPELINE").as_deref() != Ok("off")
        {
            lines.push(switch(SpecSwitch::Pipeline, true));
        }
        if checkpoint && !(self.named_targets && node.target) {
            lines.push(switch(SpecSwitch::InstallDependenciesFirst, true));
        }
        Ok(())
    }

    fn budget(&self, node: &Node<'_>) -> crate::execution_options::TacticBudget {
        self.options.tactic_budget(
            node,
            self.tactic_timeouts
                .of(node.source, node.source.package.is_project_root),
        )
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
}

fn select_indices(
    candidates: &[usize],
    width: usize,
    include: impl Fn(usize) -> Result<bool> + Sync,
) -> Result<BTreeSet<usize>> {
    let width = candidates.len().min(width);
    thread::scope(|scope| {
        let include = &include;
        let workers: Vec<_> = (0..width)
            .map(|offset| {
                scope.spawn(move || {
                    let mut selected = Vec::new();
                    for &index in candidates.iter().skip(offset).step_by(width) {
                        if include(index)? {
                            selected.push(index);
                        }
                    }
                    Ok::<_, anyhow::Error>(selected)
                })
            })
            .collect();
        let mut selected = BTreeSet::new();
        for worker in workers {
            selected.extend(worker.join().expect("parallel cache selection")?);
        }
        Ok(selected)
    })
}

fn check_targets(plan: &Plan<'_>) -> BTreeSet<usize> {
    let prerequisites: BTreeSet<_> = plan
        .nodes
        .iter()
        .flat_map(Node::dependencies)
        .copied()
        .collect();
    plan.nodes
        .iter()
        .enumerate()
        .filter(|(index, node)| {
            node.target && node.source.kind == Kind::TheoryScript && !prerequisites.contains(index)
        })
        .map(|(_, node)| node.source_index())
        .collect()
}

pub(crate) struct SpecDependencies<'a> {
    pub(crate) project: &'a Project,
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) keys: &'a [String],
}

#[derive(Default)]
pub(crate) struct DependencyLines {
    files: Vec<SpecDirective>,
    order: Vec<SpecDirective>,
    libraries: Vec<SpecDirective>,
}

impl DependencyLines {
    pub(crate) fn append(&mut self, other: Self) {
        self.files.extend(other.files);
        self.order.extend(other.order);
        self.libraries.extend(other.libraries);
    }

    pub(crate) fn order(&mut self, source: &Source) {
        self.order.push(order(source));
    }

    pub(crate) fn directives(self) -> Vec<SpecDirective> {
        self.files
            .into_iter()
            .chain(self.order)
            .chain(self.libraries)
            .collect()
    }
}

impl SpecDependencies<'_> {
    pub(crate) fn dependencies(
        &self,
        deps: &[usize],
        files: &mut BTreeMap<String, PathBuf>,
        hashes: &mut ExportHashes,
    ) -> Result<DependencyLines> {
        let (theories, libs): (Vec<_>, Vec<_>) = deps
            .iter()
            .copied()
            .partition(|&ix| self.plan.nodes[ix].source.kind == Kind::TheoryScript);
        let mut lines = DependencyLines::default();
        for &ix in &libs {
            let src = self.plan.nodes[ix].source;
            let file = hashes.take_file(&src.path, &source_path(src), files)?;
            if file.sha256 != self.plan.nodes[ix].source_hash() {
                bail!(
                    "library changed since the build was planned: {}",
                    src.path.display()
                );
            }
            lines
                .files
                .push(SpecDirective::File(SpecFileRole::Library, file));
        }
        for ix in theories {
            lines
                .order
                .push(SpecDirective::Theory(self.theory_dep(ix)?));
            lines.order.push(order(self.plan.nodes[ix].source));
        }
        for &ix in &libs {
            self.library(&self.plan.nodes[ix], &mut lines.libraries)?;
        }
        lines
            .libraries
            .extend(libs.into_iter().map(|ix| order(self.plan.nodes[ix].source)));
        Ok(lines)
    }

    pub(crate) fn theory_dep(&self, index: usize) -> Result<SpecTheory> {
        let src = self.plan.nodes[index].source;
        Ok(SpecTheory {
            target: label(src),
            stem: relative(self.project, &load_stem(src))?,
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
        let stem = relative(self.project, &load_stem(src))?;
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

    pub(crate) fn loads(&self, node: &Node<'_>, library: bool) -> Result<Vec<SpecDirective>> {
        let loads: Box<dyn Iterator<Item = &Load>> = if library {
            Box::new(node.loads.iter())
        } else {
            Box::new(node.preloads())
        };
        let mut directives = Vec::new();
        for load in loads {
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
                    (
                        SpecLoad::Object,
                        relative(self.project, &load_stem(source))?,
                    )
                }
            };
            directives.push(SpecDirective::Load(kind, name));
        }
        Ok(directives)
    }
}

fn relative(project: &Project, path: &Path) -> Result<String> {
    let rel = path
        .strip_prefix(&project.artifact_root)
        .with_context(|| format!("{} lies outside the action root", path.display()))?;
    token(&rel.to_string_lossy())
}

pub(crate) fn check_remote(node: &Node<'_>) -> Result<()> {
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
    for input in &node.staged_inputs {
        if input.relative.is_none() {
            bail!(
                "action-spec: {} can't run remotely: its extra input {} lies outside its package root",
                label(node.source),
                input.declared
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

pub(crate) fn label(src: &Source) -> String {
    format!("{}:{}", src.package.name, src.logical)
}

pub(crate) fn spec_toolchain(hol: &GitDependency) -> SpecToolchain {
    SpecToolchain {
        git: hol.git.clone(),
        rev: hol.rev.clone(),
        kernel: "stdknl".to_owned(),
    }
}

pub(crate) fn source_path(src: &Source) -> String {
    format!(
        ".holbuild/action-src/{}/{}",
        src.package.name, src.relative_path
    )
}

fn order(src: &Source) -> SpecDirective {
    let (tier, package, dir, _) = crate::plan::source_order(src);
    let field = |name: String| {
        if name.is_empty() {
            ".".to_owned()
        } else {
            name
        }
    };
    SpecDirective::Order {
        target: label(src),
        tier: tier as u64,
        package: field(package),
        dir: field(dir),
    }
}

pub(crate) struct SpecUpload<'a> {
    pub(crate) cache: &'a CacheClient,
    pub(crate) width: usize,
    pub(crate) quiet: bool,
    pub(crate) ledger: Option<&'a Ledger>,
}

impl SpecUpload<'_> {
    fn send(&self, files: &BTreeMap<String, PathBuf>, specs: &Path) -> Result<()> {
        if files.is_empty() {
            return Ok(());
        }
        let start = Instant::now();
        let result = self.transfer(files, specs);
        if let Some(path) = std::env::var_os("HOLBUILD_TIMING_LOG")
            && let Ok(mut log) = fs::OpenOptions::new().append(true).create(true).open(path)
        {
            let status = if result.is_ok() { "ok" } else { "fail" };
            let _ = writeln!(
                log,
                "phase name=action_spec.upload ms={} status={status}",
                start.elapsed().as_millis()
            );
        }
        result
    }

    fn transfer(&self, files: &BTreeMap<String, PathBuf>, specs: &Path) -> Result<()> {
        let total = files.len();
        if !self.quiet {
            eprintln!("uploading to remote cache: 0/{total} files");
        }
        let remaining = Mutex::new(files.iter());
        let stopped = AtomicBool::new(false);
        let work = || {
            while let Some((digest, path)) = next_file(&remaining, &stopped) {
                let ledger = self.ledger.filter(|_| !path.starts_with(specs));
                if ledger.is_some_and(|ledger| ledger.knows(LedgerEntry::Blob, digest)) {
                    continue;
                }
                let elapsed = Instant::now();
                let sent = self.cache.put_blob_wait(digest, path, || {
                    !stopped.load(Ordering::Acquire) && elapsed.elapsed() < Duration::from_secs(180)
                });
                if matches!(sent, Ok(true)) {
                    if let Some(ledger) = ledger {
                        ledger.learn(LedgerEntry::Blob, digest);
                    }
                } else if !stopped.swap(true, Ordering::AcqRel) {
                    let message = || format!("could not upload {}", path.display());
                    sent.with_context(message)?;
                    bail!("{}: skipped", message());
                }
            }
            Ok(())
        };
        thread::scope(|scope| {
            let workers: Vec<_> = (0..total.min(self.width))
                .map(|_| scope.spawn(work))
                .collect();
            for worker in workers {
                worker
                    .join()
                    .map_err(|_| anyhow::anyhow!("remote cache upload thread panicked"))??;
            }
            Ok::<_, anyhow::Error>(())
        })?;
        if !self.quiet {
            eprintln!("uploading to remote cache: {total}/{total} files");
        }
        Ok(())
    }
}

fn next_file<'a>(
    remaining: &Mutex<impl Iterator<Item = (&'a String, &'a PathBuf)>>,
    stopped: &AtomicBool,
) -> Option<(&'a String, &'a PathBuf)> {
    let mut files: MutexGuard<'_, _> = remaining.lock().expect("upload files");
    if stopped.load(Ordering::Acquire) {
        return None;
    }
    files.next()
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

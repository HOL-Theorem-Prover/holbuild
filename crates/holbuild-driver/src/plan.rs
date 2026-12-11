mod inputs;
mod record;

pub(crate) use record::{PlanningInputs, Session as PlanRecord};

pub(crate) use inputs::{StagedInput, extra_inputs_key};

use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::{ActionDep, ActionPolicy, ActionText, file_sha256, sha256_hex};

use crate::analysis::{Analysis, Facts, Request};
use crate::sources::{Artifacts, Kind, Source};
use crate::{kv, runtime};
use std::ops::Range;

/// Build-wide lines in every action text. The theory manifest version is
/// bumped when that format changes, so every key changes.
const CONFIG: [&str; 1] = ["theory_manifest_version=5"];

/// What a node loads, besides its own source.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Load {
    /// A theory HOL provides.
    Theory(String),
    /// A library HOL provides.
    Library(String),
    /// Another node of the plan, by its index.
    Node(usize),
}

pub(crate) struct Node<'a> {
    pub(crate) source: &'a Source,
    source_index: usize,
    pub(crate) artifacts: Artifacts,
    pub(crate) policy: ActionPolicy,
    pub(crate) target: bool,
    source_hash: String,
    pub(crate) source_name: Option<String>,
    pub(crate) extra_lines: Vec<String>,
    input_lines: Range<usize>,
    pub(crate) staged_inputs: Vec<StagedInput>,
    pub(crate) extra_inputs_key: Option<String>,
    pub(crate) extra_outputs: Vec<String>,
    /// In Holmake's load order.
    pub(crate) loads: Vec<Load>,
    preload_nodes: BTreeSet<usize>,
    dependencies: Vec<usize>,
}

impl Node<'_> {
    pub(crate) fn preloads(&self) -> impl Iterator<Item = &Load> {
        self.loads.iter().filter(|load| match load {
            Load::Node(index) => self.preload_nodes.contains(index),
            _ => true,
        })
    }

    pub(crate) fn source_index(&self) -> usize {
        self.source_index
    }

    pub(crate) fn source_hash(&self) -> &str {
        &self.source_hash
    }

    pub(crate) fn dependencies(&self) -> &[usize] {
        &self.dependencies
    }
}

/// A planned source before the plan's nodes are numbered.
struct Found {
    artifacts: Artifacts,
    source_hash: String,
    declarations: Facts,
    facts: Vec<ResolvedFact>,
}

/// The nodes a build needs, each after everything it loads.
pub(crate) struct Plan<'a> {
    pub(crate) nodes: Vec<Node<'a>>,
}

/// Where HOL's own compiled libraries are.
pub(crate) struct Sigobj<'a>(pub(crate) &'a Path);

impl Sigobj<'_> {
    fn provides(&self, name: &str) -> bool {
        ["uo", "ui"]
            .iter()
            .any(|ext| self.0.join(format!("{name}.{ext}")).is_file())
    }
}

pub(crate) struct DraftPlan<'a> {
    sources: &'a [Source],
    targets: Vec<usize>,
    found: BTreeMap<usize, Found>,
}

impl<'a> DraftPlan<'a> {
    /// Plans TARGETS, in order, and everything they load.
    pub(crate) fn new(
        sources: &'a [Source],
        targets: &[usize],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
    ) -> Result<Self> {
        Self::with_record(sources, targets, analysis, sigobj, None)
    }

    pub(crate) fn with_record(
        sources: &'a [Source],
        targets: &[usize],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
        mut record: Option<&mut PlanRecord>,
    ) -> Result<Self> {
        let resolver = Resolver::new(sources, sigobj);
        let mut found: BTreeMap<usize, Found> = BTreeMap::new();
        let mut frontier: Vec<usize> = targets.to_vec();
        while !frontier.is_empty() {
            frontier.retain(|index| !found.contains_key(index));
            frontier.sort_unstable();
            frontier.dedup();
            let mut next = Vec::new();
            for (index, node) in
                resolver.plan_frontier(&frontier, analysis, record.as_deref_mut())?
            {
                next.extend(node.facts.iter().flat_map(ResolvedFact::nodes));
                found.insert(index, node);
            }
            frontier = next;
        }
        Ok(Self {
            sources,
            targets: targets.to_vec(),
            found,
        })
    }

    pub(crate) fn owners(&self) -> Vec<usize> {
        self.found
            .iter()
            .filter(|(_, node)| {
                node.declarations
                    .extra_outputs
                    .iter()
                    .any(|path| crate::sources::discoverable_generated_source(path))
            })
            .map(|(&index, _)| index)
            .collect()
    }

    pub(crate) fn finish(self) -> Result<Plan<'a>> {
        self.finish_recorded(None)
    }

    pub(crate) fn finish_recorded(self, mut record: Option<&mut PlanRecord>) -> Result<Plan<'a>> {
        report_graph(self.sources, &self.found)?;
        let mut declarations = inputs::Declarations::new(self.sources);
        for (&index, node) in &self.found {
            inputs::prepare(
                &self.sources[index],
                &node.declarations,
                &mut declarations,
                |observed| {
                    record
                        .as_deref_mut()
                        .map_or(Ok(()), |session| session.observe_generator(observed))
                },
            )?;
        }
        let nodes = crate::timing::phase("dependency.toposort", || {
            order(
                self.sources,
                &self.targets,
                self.found,
                declarations,
                record,
            )
        })?;
        crate::extra_outputs::validate_owners(&nodes)?;
        Ok(Plan { nodes })
    }
}

impl<'a> Plan<'a> {
    /// Plans TARGETS, in order, and everything they load.
    pub(crate) fn new(
        sources: &'a [Source],
        targets: &[usize],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
    ) -> Result<Self> {
        DraftPlan::new(sources, targets, analysis, sigobj)?.finish()
    }

    pub(crate) fn describe(&self, keys: &[String]) -> io::Result<()> {
        let mut out = io::stdout().lock();
        for (node, key) in self.nodes.iter().zip(keys) {
            let source = node.source;
            writeln!(
                out,
                "{} ({}, package {})",
                source.logical,
                source.kind.name(),
                source.package.name
            )?;
            writeln!(out, "  source: {}", source.label())?;
            let ui = source
                .package
                .obj_dir
                .join(format!("{}.ui", source.relative_stem()))
                .display()
                .to_string();
            let objects = if source.kind == Kind::Sig {
                ui
            } else {
                format!(
                    "{ui}, {}",
                    source
                        .package
                        .obj_dir
                        .join(format!("{}.uo", source.relative_stem()))
                        .display()
                )
            };
            writeln!(out, "  objects: {objects}")?;
            writeln!(out, "  input_key: {key}")?;
            print_list(
                &mut out,
                "project deps",
                node.loads.iter().filter_map(|load| match load {
                    Load::Node(index) => Some(self.nodes[*index].source.logical.as_str()),
                    _ => None,
                }),
            )?;
            print_list(
                &mut out,
                "external theories",
                node.loads.iter().filter_map(|load| match load {
                    Load::Theory(name) => Some(name.as_str()),
                    _ => None,
                }),
            )?;
            print_list(
                &mut out,
                "external libs",
                node.loads.iter().filter_map(|load| match load {
                    Load::Library(name) => Some(name.as_str()),
                    _ => None,
                }),
            )?;
        }
        Ok(())
    }

    /// Each node's input key, under the given toolchain key.
    pub(crate) fn input_keys(&self, toolchain_key: &str) -> Vec<String> {
        self.keys_with(toolchain_key, |_, _| None)
    }

    pub(crate) fn self_key(&self, node: &Node<'_>, toolchain_key: &str) -> String {
        let deps = self.action_deps(node, None);
        let mut config = node.config();
        let input_key = node
            .extra_inputs_key
            .as_ref()
            .map(|key| format!("extra_inputs={key}"));
        if let Some(line) = input_key.as_deref() {
            let range = &node.input_lines;
            config.splice(CONFIG.len() + range.start..CONFIG.len() + range.end, [line]);
        }
        node.action_text(toolchain_key, &config, &deps).self_key()
    }

    pub(crate) fn render_action_text(
        &self,
        node: &Node<'_>,
        toolchain_key: &str,
        keys: &[String],
    ) -> String {
        let deps = self.action_deps(node, Some(keys));
        let config = node.config();
        node.action_text(toolchain_key, &config, &deps).render()
    }

    fn action_deps(&self, node: &Node<'_>, keys: Option<&[String]>) -> Vec<ActionDep> {
        node.loads
            .iter()
            .map(|load| match load {
                Load::Theory(name) => ActionDep::HolTheory(name.clone()),
                Load::Library(name) => ActionDep::HolLibrary(name.clone()),
                Load::Node(index) => {
                    let dep = self.nodes[*index].source;
                    ActionDep::Source {
                        package: dep.package.name.clone(),
                        logical: dep.logical.clone(),
                        key: keys.map_or_else(String::new, |keys| keys[*index].clone()),
                    }
                }
            })
            .collect()
    }

    pub(crate) fn dependency_order(&self, node: &Node<'_>) -> Vec<usize> {
        fn visit(
            plan: &Plan<'_>,
            index: usize,
            seen: &mut BTreeSet<usize>,
            output: &mut Vec<usize>,
        ) {
            if seen.insert(index) {
                for &dep in &plan.nodes[index].dependencies {
                    visit(plan, dep, seen, output);
                }
                output.push(index);
            }
        }
        let mut order = Vec::new();
        let mut seen = BTreeSet::new();
        for &dep in &node.dependencies {
            visit(self, dep, &mut seen, &mut order);
        }
        order
    }

    pub(crate) fn dependency_key(
        &self,
        node: &Node<'_>,
        keys: &[String],
        toolchain: &str,
        heap_runtime: &str,
    ) -> String {
        let mut lines = vec![
            "holbuild-dependency-context-v4".to_owned(),
            format!("toolchain_key={toolchain}"),
            format!("runtime={heap_runtime}"),
        ];
        lines.extend(
            self.dependency_order(node)
                .into_iter()
                .map(|index| format!("project {} {}", self.nodes[index].source.key(), keys[index])),
        );
        lines.extend(self.preload_lines(node));
        sha256_hex(kv::render(&lines))
    }

    pub(crate) fn preload_lines(&self, node: &Node<'_>) -> impl Iterator<Item = String> {
        node.preloads().map(|load| match load {
            Load::Theory(name) => format!("external_theory {name}"),
            Load::Library(name) => format!("external_lib {name}"),
            Load::Node(index) => format!("project_load {}", self.nodes[*index].source.label()),
        })
    }
}

impl Node<'_> {
    fn config(&self) -> Vec<&str> {
        CONFIG
            .into_iter()
            .chain(self.extra_lines.iter().map(String::as_str))
            .collect()
    }

    fn action_text<'a>(
        &'a self,
        toolchain: &'a str,
        config: &'a [&'a str],
        deps: &'a [ActionDep],
    ) -> ActionText<'a> {
        ActionText {
            toolchain,
            kind: self.source.kind.name(),
            package: &self.source.package.name,
            logical: &self.source.logical,
            source: &self.source.relative_path,
            source_sha256: &self.source_hash,
            source_name: self.source_name.as_deref(),
            policy: self.policy,
            config,
            deps,
        }
    }
}

pub(crate) fn heap_runtime_key() -> Result<String> {
    let root = runtime::root();
    let mut files = runtime::SESSION_FILES.to_vec();
    files.extend([
        "sml/checkpoint_save_runtime.sml",
        "sml/ahead_load_runtime.sml",
    ]);
    files.sort_unstable();
    let mut lines = vec!["holbuild-heap-runtime-v5".to_owned()];
    for file in files {
        let hash = file_sha256(&root.join(file))?;
        lines.push(format!("{file} {hash}"));
    }
    Ok(sha256_hex(kv::render(&lines)))
}

/// `<obj>/<dir>/<name>.uo.deps`, the package's copy of a source's facts.
pub(crate) fn deps_cache_path(source: &Source) -> PathBuf {
    source.package.obj_dir.join(format!(
        "{}.{}.deps",
        source.relative_stem(),
        source.kind.object_extension()
    ))
}

impl Plan<'_> {
    pub(crate) fn compare_record(
        &self,
        full: &Self,
        keys: &[String],
        toolchain: &str,
    ) -> Result<()> {
        if self.nodes.len() != full.nodes.len() {
            bail!("plan record check failed: selected nodes differ");
        }
        for (cached, fresh) in self.nodes.iter().zip(&full.nodes) {
            if cached.source_index != fresh.source_index
                || cached.target != fresh.target
                || cached.source_hash != fresh.source_hash
                || cached.loads != fresh.loads
                || cached.preload_nodes != fresh.preload_nodes
                || cached.dependencies != fresh.dependencies
                || cached.extra_lines != fresh.extra_lines
                || cached.extra_outputs != fresh.extra_outputs
            {
                bail!(
                    "plan record check failed: {} differs",
                    cached.source.logical
                );
            }
        }
        if full.input_keys(toolchain) != keys {
            bail!("plan record check failed: action keys differ");
        }
        Ok(())
    }

    fn keys_with(
        &self,
        toolchain_key: &str,
        known: impl Fn(&Node<'_>, &[String]) -> Option<String>,
    ) -> Vec<String> {
        let mut keys = Vec::with_capacity(self.nodes.len());
        for node in &self.nodes {
            keys.push(known(node, &keys).unwrap_or_else(|| {
                let deps = self.action_deps(node, Some(&keys));
                node.action_text(toolchain_key, &node.config(), &deps).key()
            }));
        }
        keys
    }
}

/// A load before the plan's nodes are numbered.
#[derive(Clone, PartialEq, Eq)]
enum Resolved {
    External(Load),
    Source(usize),
}

impl Resolved {
    fn node(&self) -> Option<usize> {
        match self {
            Self::Source(index) => Some(*index),
            Self::External(_) => None,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Reason {
    ExtractedLoad,
    Mention,
    DeclaredDependency,
    DeclaredLoad,
    ExtraInput,
    Companion,
}

impl Reason {
    fn label(self) -> &'static str {
        match self {
            Self::ExtractedLoad => "extracted-load",
            Self::Mention => "holdep-mention",
            Self::DeclaredDependency => "declared-dependency",
            Self::DeclaredLoad => "declared-load",
            Self::ExtraInput => "extra-input",
            Self::Companion => "signature-companion",
        }
    }
}

#[derive(Clone, PartialEq, Eq)]
struct ResolvedFact {
    reason: Reason,
    name: String,
    matches: Vec<Resolved>,
}

impl ResolvedFact {
    fn nodes(&self) -> impl Iterator<Item = usize> + '_ {
        self.matches.iter().filter_map(Resolved::node)
    }
}

struct Resolver<'a, 's> {
    sources: &'a [Source],
    by_logical: BTreeMap<&'a str, Vec<usize>>,
    sigobj: &'s Sigobj<'s>,
}

impl<'a, 's> Resolver<'a, 's> {
    fn new(sources: &'a [Source], sigobj: &'s Sigobj<'s>) -> Self {
        let mut by_logical: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
        for (index, source) in sources.iter().enumerate() {
            by_logical.entry(&source.logical).or_default().push(index);
        }
        Self {
            sources,
            by_logical,
            sigobj,
        }
    }

    fn signature_companion(&self, source: &Source) -> Option<usize> {
        (source.kind == Kind::Sml)
            .then(|| &self.by_logical[source.logical.as_str()])?
            .iter()
            .copied()
            .find(|&index| {
                let other = &self.sources[index];
                other.kind == Kind::Sig && other.package.name == source.package.name
            })
    }

    fn resolve(&self, index: usize, deps: &Facts) -> Result<Vec<ResolvedFact>> {
        let source = &self.sources[index];
        if let Some(used) = deps.uses.first() {
            bail!(
                "unsupported use {used} in {}; declare a project module and load it instead",
                source.label()
            );
        }
        let mut facts = Vec::new();
        for (reason, names) in [
            (Reason::ExtractedLoad, &deps.loads),
            (Reason::Mention, &deps.mentions),
        ] {
            for name in names {
                facts.push(self.resolve_name(index, reason, name)?);
            }
        }
        if let Some(rules) = source.rules() {
            for (reason, names) in [
                (Reason::DeclaredDependency, &rules.deps),
                (Reason::DeclaredLoad, &rules.loads),
            ] {
                for name in names {
                    facts.push(self.resolve_name(index, reason, name)?);
                }
            }
            facts.extend(rules.inputs.iter().map(|input| ResolvedFact {
                reason: Reason::ExtraInput,
                name: input.clone(),
                matches: Vec::new(),
            }));
        }
        if let Some(companion) = self.signature_companion(source) {
            facts.push(ResolvedFact {
                reason: Reason::Companion,
                name: source.logical.clone(),
                matches: vec![Resolved::Source(companion)],
            });
        }
        Ok(facts)
    }

    fn resolve_name(&self, index: usize, reason: Reason, name: &str) -> Result<ResolvedFact> {
        let candidates = self.candidates(index, name);
        let matches = if candidates.is_empty() {
            self.external(index, reason, name)?
                .into_iter()
                .map(Resolved::External)
                .collect()
        } else {
            candidates.into_iter().map(Resolved::Source).collect()
        };
        Ok(ResolvedFact {
            reason,
            name: name.to_owned(),
            matches,
        })
    }

    fn external(&self, index: usize, reason: Reason, name: &str) -> Result<Option<Load>> {
        let source = &self.sources[index];
        let theory = is_theory_name(name);
        let found = || self.sigobj.provides(name);
        match reason {
            Reason::ExtractedLoad if theory => Ok(Some(Load::Theory(name.to_owned()))),
            Reason::ExtractedLoad if found() => Ok(Some(Load::Library(name.to_owned()))),
            Reason::ExtractedLoad => bail!("unresolved load {name} in {}", source.label()),
            Reason::Mention if found() && theory => Ok(Some(Load::Theory(name.to_owned()))),
            Reason::Mention if found() => Ok(Some(Load::Library(name.to_owned()))),
            Reason::Mention if theory && name != source.logical => bail!(
                "unknown theory {name} in {}: no source in the project, its packages or HOL provides it",
                source.label()
            ),
            Reason::Mention => Ok(None),
            Reason::DeclaredLoad => Ok(Some(Load::Library(name.to_owned()))),
            Reason::DeclaredDependency => {
                bail!("unresolved action dependency {name} in {}", source.label())
            }
            Reason::ExtraInput | Reason::Companion => unreachable!(),
        }
    }

    fn candidates(&self, index: usize, name: &str) -> Vec<usize> {
        self.by_logical
            .get(name)
            .into_iter()
            .flatten()
            .copied()
            .filter(|&candidate| candidate != index)
            .collect()
    }
}

fn is_theory_name(name: &str) -> bool {
    name.len() > "Theory".len() && name.ends_with("Theory")
}

/// Numbers the found sources depth first from the targets, in their order,
/// so each comes after what it loads, and sorts each node's loads into
/// Holmake's order.
struct FrontierSource {
    index: usize,
    artifacts: Artifacts,
    source_hash: String,
}

impl Resolver<'_, '_> {
    fn plan_frontier(
        &self,
        frontier: &[usize],
        analysis: &Analysis<'_>,
        mut record: Option<&mut record::Session>,
    ) -> Result<Vec<(usize, Found)>> {
        let planned = frontier
            .iter()
            .map(|&index| {
                let source = &self.sources[index];
                let artifacts = source
                    .kind
                    .artifacts(self.signature_companion(source).is_some());
                let generator = source.prepare()?;
                if let Some(record) = record.as_deref_mut() {
                    record.observe_generator(generator)?;
                }
                let source_hash = record.as_deref_mut().map_or_else(
                    || file_sha256(&source.path),
                    |session| session.hash(&source.path),
                )?;
                Ok(FrontierSource {
                    index,
                    artifacts,
                    source_hash,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let old = |entry: &FrontierSource| {
            record
                .as_deref()
                .and_then(|session| session.node(entry.index))
        };
        let requests: Vec<_> = planned
            .iter()
            .filter(|entry| old(entry).is_none_or(|node| node.hash != entry.source_hash))
            .map(|entry| {
                let source = &self.sources[entry.index];
                Request {
                    source: source.path.clone(),
                    source_hash: entry.source_hash.clone(),
                    cache: deps_cache_path(source),
                }
            })
            .collect();
        let mut results = analysis.deps(&requests)?.into_iter();
        planned
            .into_iter()
            .map(|entry| {
                let previous = record
                    .as_deref()
                    .and_then(|session| session.node(entry.index));
                let (declarations, facts) =
                    if let Some(node) = previous.filter(|node| node.hash == entry.source_hash) {
                        (node.deps.clone(), node.edges.clone())
                    } else {
                        let deps = results.next().unwrap_or_else(|| unreachable!());
                        let edges = if let Some(node) = previous.filter(|node| node.deps == deps) {
                            node.edges.clone()
                        } else {
                            self.resolve(entry.index, &deps)?
                        };
                        if let Some(session) = record.as_deref_mut() {
                            session.reanalysed(entry.index, &deps);
                        }
                        (deps, edges)
                    };
                Ok((
                    entry.index,
                    Found {
                        artifacts: entry.artifacts,
                        source_hash: entry.source_hash,
                        declarations,
                        facts,
                    },
                ))
            })
            .collect()
    }
}

fn order<'a>(
    sources: &'a [Source],
    targets: &[usize],
    mut found: BTreeMap<usize, Found>,
    mut declarations_index: inputs::Declarations<'a>,
    mut record: Option<&mut PlanRecord>,
) -> Result<Vec<Node<'a>>> {
    let mut sorted = Vec::with_capacity(found.len());
    let mut state: BTreeMap<usize, bool> = BTreeMap::new();
    for &target in targets {
        visit(
            sources,
            &found,
            target,
            &mut state,
            &mut Vec::new(),
            &mut sorted,
        )?;
    }
    let position: BTreeMap<usize, usize> = sorted
        .iter()
        .enumerate()
        .map(|(at, &index)| (index, at))
        .collect();
    sorted
        .iter()
        .map(|index| {
            let Found {
                artifacts,
                source_hash,
                declarations,
                facts,
            } = found.remove(index).unwrap_or_else(|| unreachable!());
            let dependencies = facts
                .iter()
                .flat_map(ResolvedFact::nodes)
                .map(|id| position[&id])
                .collect();
            let preload_nodes = facts
                .iter()
                .filter(|fact| fact.reason != Reason::DeclaredDependency)
                .flat_map(ResolvedFact::nodes)
                .filter(|&id| sources[id].kind != Kind::Sig)
                .map(|id| position[&id])
                .collect();
            let loads = node_loads(sources, &sorted, &position, &facts);
            let inputs = inputs::collect(
                &sources[*index],
                &declarations,
                &mut declarations_index,
                record.as_deref_mut(),
            )?;
            let node = Node {
                source: &sources[*index],
                source_index: *index,
                artifacts,
                policy: sources[*index]
                    .rules()
                    .map_or(ActionPolicy::DEFAULT, |rule| rule.execution),
                target: targets.contains(index),
                source_hash,
                extra_lines: inputs.lines,
                source_name: (sources[*index].kind == Kind::TheoryScript)
                    .then(|| sources[*index].toolchain_source_name())
                    .flatten(),
                input_lines: inputs.input_lines,
                staged_inputs: inputs.staged,
                extra_inputs_key: inputs.key,
                extra_outputs: inputs.extra_outputs,
                loads,
                preload_nodes,
                dependencies,
            };
            if let Some(session) = record.as_deref_mut() {
                session.capture(&node, declarations, facts);
            }
            Ok(node)
        })
        .collect()
}

fn node_loads(
    sources: &[Source],
    order: &[usize],
    position: &BTreeMap<usize, usize>,
    facts: &[ResolvedFact],
) -> Vec<Load> {
    let mut seen = BTreeSet::new();
    let mut loads: Vec<_> = facts
        .iter()
        .flat_map(|fact| &fact.matches)
        .map(|edge| match edge {
            Resolved::External(load) => load.clone(),
            Resolved::Source(source) => Load::Node(position[source]),
        })
        .filter(|load| seen.insert(load.clone()))
        .collect();
    loads.sort_by_cached_key(|load| load_order(sources, order, load));
    loads
}

fn visit(
    sources: &[Source],
    found: &BTreeMap<usize, Found>,
    index: usize,
    state: &mut BTreeMap<usize, bool>,
    path: &mut Vec<usize>,
    sorted: &mut Vec<usize>,
) -> Result<()> {
    match state.get(&index) {
        Some(true) => return Ok(()),
        Some(false) => {
            let start = path
                .iter()
                .position(|&on_path| on_path == index)
                .unwrap_or(0);
            let cycle: Vec<&str> = path[start..]
                .iter()
                .chain([&index])
                .map(|&node| sources[node].logical.as_str())
                .collect();
            bail!("dependency cycle: {}", cycle.join(" -> "));
        }
        None => {}
    }
    state.insert(index, false);
    path.push(index);
    for dep in found[&index].facts.iter().flat_map(ResolvedFact::nodes) {
        visit(sources, found, dep, state, path, sorted)?;
    }
    path.pop();
    state.insert(index, true);
    sorted.push(index);
    Ok(())
}

/// Holmake's order: HOL's objects by name, then each package's by
/// directory and file name.
fn load_order(
    sources: &[Source],
    sorted: &[usize],
    load: &Load,
) -> (usize, String, String, String, u8) {
    match load {
        Load::Theory(name) => (0, String::new(), "sigobj".to_owned(), name.clone(), 0),
        Load::Library(name) => (0, String::new(), "sigobj".to_owned(), name.clone(), 1),
        Load::Node(at) => {
            let (tier, package, dir, name) = source_order(&sources[sorted[*at]]);
            (tier, package, dir, name, 0)
        }
    }
}

pub(crate) type LoadOrder = (usize, String, String, String);

/// Where Holmake puts a project source among a node's loads.
pub(crate) fn source_order(source: &Source) -> LoadOrder {
    if source.package.name == "hol" {
        return (
            0,
            String::new(),
            "sigobj".to_owned(),
            source.logical.clone(),
        );
    }
    if let Some(dir) = &source.package.toolchain_dir {
        return (
            0,
            String::new(),
            crate::project::under(dir, source.relative_dir())
                .to_string_lossy()
                .into_owned(),
            source.logical.clone(),
        );
    }
    (
        source.package.tier,
        source.package.name.clone(),
        source.relative_dir().to_owned(),
        source.logical.clone(),
    )
}

fn report_graph(sources: &[Source], found: &BTreeMap<usize, Found>) -> Result<()> {
    let Some(path) = env::var_os("HOLBUILD_TEST_RESOLVED_GRAPH") else {
        return Ok(());
    };
    if found.is_empty() {
        return Ok(());
    }
    let label = |index: usize| format!("{}:{}", sources[index].label(), sources[index].logical);
    let mut records = GraphRecords::default();
    for (&index, node) in found {
        let from = label(index);
        for fact in &node.facts {
            let reason = fact.reason.label();
            let name = &fact.name;
            records
                .symbolic
                .push(format!("symbolic {from} {reason} {name}"));
            for target in fact.nodes() {
                let to = label(target);
                records
                    .resolved
                    .push(format!("resolved {from} {to} {reason} {name}"));
                records
                    .reverse
                    .entry(target)
                    .or_default()
                    .push(format!("reverse {to} {from} {reason} {name}"));
            }
            if matches!(fact.reason, Reason::ExtraInput) {
                records
                    .external
                    .push(format!("external {from} input {reason} {name}"));
            }
            for matched in &fact.matches {
                if let Resolved::External(load) = matched {
                    let kind = if matches!(load, Load::Theory(_)) {
                        "theory"
                    } else {
                        "library"
                    };
                    records
                        .external
                        .push(format!("external {from} {kind} {reason} {name}"));
                }
            }
        }
    }
    let lines: Vec<_> = records
        .symbolic
        .into_iter()
        .chain(records.resolved)
        .chain(records.reverse.into_values().flatten())
        .chain(records.external)
        .collect();
    crate::files::write_atomic(path.as_ref(), &crate::kv::render(&lines))?;
    Ok(())
}

#[derive(Default)]
struct GraphRecords {
    symbolic: Vec<String>,
    resolved: Vec<String>,
    reverse: BTreeMap<usize, Vec<String>>,
    external: Vec<String>,
}

fn print_list<'a>(
    out: &mut impl Write,
    label: &str,
    values: impl Iterator<Item = &'a str>,
) -> io::Result<()> {
    let list = values.collect::<Vec<_>>().join(", ");
    if !list.is_empty() {
        writeln!(out, "  {label}: {list}")?;
    }
    Ok(())
}

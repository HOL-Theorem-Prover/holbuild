use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::{ActionDep, ActionPolicy, ActionText, file_sha256, sha256_hex};

use crate::analysis::{Analysis, Facts, Request};
use crate::sources::{Artifacts, Kind, Source};
use crate::{kv, runtime};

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
    pub(crate) artifacts: Artifacts,
    pub(crate) policy: ActionPolicy,
    pub(crate) target: bool,
    source_hash: String,
    /// In Holmake's load order.
    pub(crate) loads: Vec<Load>,
    dependencies: Vec<usize>,
}

impl Node<'_> {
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
    edges: Vec<Resolved>,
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

impl<'a> Plan<'a> {
    /// Plans TARGETS, in order, and everything they load.
    pub(crate) fn new(
        sources: &'a [Source],
        targets: &[usize],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
    ) -> Result<Self> {
        let resolver = Resolver::new(sources, sigobj);
        let mut found: BTreeMap<usize, Found> = BTreeMap::new();
        let mut frontier: Vec<usize> = targets.to_vec();
        while !frontier.is_empty() {
            frontier.retain(|index| !found.contains_key(index));
            frontier.sort_unstable();
            frontier.dedup();
            let planned = frontier
                .iter()
                .map(|&index| resolver.plannable(index))
                .collect::<Result<Vec<(Artifacts, String)>>>()?;
            let requests: Vec<Request> = frontier
                .iter()
                .zip(&planned)
                .map(|(&index, (_, hash))| Request {
                    source: sources[index].path.clone(),
                    source_hash: hash.clone(),
                    cache: deps_cache_path(&sources[index]),
                })
                .collect();
            let mut next = Vec::new();
            for ((index, (artifacts, source_hash)), facts) in
                frontier.iter().zip(planned).zip(analysis.deps(&requests)?)
            {
                let edges = resolver.resolve(*index, &facts)?;
                next.extend(edges.iter().filter_map(Resolved::node));
                found.insert(
                    *index,
                    Found {
                        artifacts,
                        source_hash,
                        edges,
                    },
                );
            }
            frontier = next;
        }
        Ok(Self {
            nodes: order(sources, targets, found)?,
        })
    }

    /// Each node's input key, under the given toolchain key.
    pub(crate) fn input_keys(&self, toolchain_key: &str) -> Vec<String> {
        let mut keys = Vec::with_capacity(self.nodes.len());
        for node in &self.nodes {
            let deps = self.action_deps(node, Some(&keys));
            keys.push(node.action_text(toolchain_key, &deps).key());
        }
        keys
    }

    pub(crate) fn self_key(&self, node: &Node<'_>, toolchain_key: &str) -> String {
        let deps = self.action_deps(node, None);
        node.action_text(toolchain_key, &deps).self_key()
    }

    pub(crate) fn render_action_text(
        &self,
        node: &Node<'_>,
        toolchain_key: &str,
        keys: &[String],
    ) -> String {
        let deps = self.action_deps(node, Some(keys));
        node.action_text(toolchain_key, &deps).render()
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
        node.loads.iter().map(|load| match load {
            Load::Theory(name) => format!("external_theory {name}"),
            Load::Library(name) => format!("external_lib {name}"),
            Load::Node(index) => format!("project_load {}", self.nodes[*index].source.label()),
        })
    }
}

impl Node<'_> {
    fn action_text<'a>(&'a self, toolchain: &'a str, deps: &'a [ActionDep]) -> ActionText<'a> {
        ActionText {
            toolchain,
            kind: self.source.kind.name(),
            package: &self.source.package.name,
            logical: &self.source.logical,
            source: &self.source.relative_path,
            source_sha256: &self.source_hash,
            policy: self.policy,
            config: &CONFIG,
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
fn deps_cache_path(source: &Source) -> PathBuf {
    source
        .package
        .obj_dir
        .join(format!("{}.uo.deps", source.relative_stem()))
}

/// A load before the plan's nodes are numbered.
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

    /// What the source builds into, and its hash, if this build can plan it.
    fn plannable(&self, index: usize) -> Result<(Artifacts, String)> {
        let source = &self.sources[index];
        let label = source.label();
        let artifacts = source.kind.artifacts(&label)?;
        let signature = self.by_logical[source.logical.as_str()]
            .iter()
            .map(|&other| &self.sources[other])
            .find(|other| other.kind == Kind::Sig && other.package.name == source.package.name);
        if let Some(signature) = signature {
            bail!(
                "{label}: its signature {} is not supported by this build yet",
                signature.label()
            );
        }
        Ok((artifacts, file_sha256(&source.path)?))
    }

    fn resolve(&self, index: usize, deps: &Facts) -> Result<Vec<Resolved>> {
        let source = &self.sources[index];
        if let Some(used) = deps.uses.first() {
            bail!(
                "unsupported use {used} in {}; declare a project module and load it instead",
                source.label()
            );
        }
        if let Some(extra) = deps.extra_deps.first().or(deps.extra_outputs.first()) {
            bail!(
                "{}: holbuild_extra_deps and holbuild_extra_outputs ({extra}) are not supported by this build yet",
                source.label()
            );
        }
        let mut resolved = Vec::new();
        let mut external = BTreeSet::new();
        for name in &deps.loads {
            let candidates = self.candidates(index, name);
            if !candidates.is_empty() {
                resolved.extend(candidates.into_iter().map(Resolved::Source));
            } else if is_theory_name(name) {
                external.insert(Load::Theory(name.clone()));
            } else if self.sigobj.provides(name) {
                external.insert(Load::Library(name.clone()));
            } else {
                bail!("unresolved load {name} in {}", source.label());
            }
        }
        for name in &deps.mentions {
            let candidates = self.candidates(index, name);
            if !candidates.is_empty() {
                resolved.extend(candidates.into_iter().map(Resolved::Source));
            } else if self.sigobj.provides(name) {
                external.insert(if is_theory_name(name) {
                    Load::Theory(name.clone())
                } else {
                    Load::Library(name.clone())
                });
            } else if is_theory_name(name) && *name != source.logical {
                bail!(
                    "unknown theory {name} in {}: no source in the project, its packages or HOL provides it",
                    source.label()
                );
            }
        }
        resolved.extend(external.into_iter().map(Resolved::External));
        Ok(resolved)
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
fn order<'a>(
    sources: &'a [Source],
    targets: &[usize],
    mut found: BTreeMap<usize, Found>,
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
    Ok(sorted
        .iter()
        .map(|index| {
            let Found {
                artifacts,
                source_hash,
                edges,
            } = found.remove(index).unwrap_or_else(|| unreachable!());
            let dependencies = edges
                .iter()
                .filter_map(Resolved::node)
                .map(|id| position[&id])
                .collect();
            let mut loads: Vec<Load> = edges
                .into_iter()
                .map(|edge| match edge {
                    Resolved::External(load) => load,
                    Resolved::Source(source) => Load::Node(position[&source]),
                })
                .collect();
            loads.sort_by_cached_key(|load| load_order(sources, &sorted, load));
            loads.dedup();
            Node {
                source: &sources[*index],
                artifacts,
                policy: ActionPolicy::DEFAULT,
                target: targets.contains(index),
                source_hash,
                loads,
                dependencies,
            }
        })
        .collect())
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
    for dep in found[&index].edges.iter().filter_map(Resolved::node) {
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
) -> (u8, String, String, String, u8) {
    match load {
        Load::Theory(name) => (0, String::new(), "sigobj".to_owned(), name.clone(), 0),
        Load::Library(name) => (0, String::new(), "sigobj".to_owned(), name.clone(), 1),
        Load::Node(at) => {
            let source = &sources[sorted[*at]];
            (
                source.package.tier,
                source.package.name.clone(),
                source.relative_dir().to_owned(),
                source.logical.clone(),
                0,
            )
        }
    }
}

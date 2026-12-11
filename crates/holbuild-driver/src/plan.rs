use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, anyhow, bail};

use crate::analysis::{Analysis, Facts, Request};
use crate::hash::{file_sha256, sha256_hex};
use crate::kv;
use crate::sources::{Kind, Source};

/// Bumped when the theory manifest format changes, so every key changes.
const THEORY_MANIFEST_VERSION: u32 = 5;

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
    source_hash: String,
    /// In Holmake's load order.
    pub(crate) loads: Vec<Load>,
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
    pub(crate) fn new(
        sources: &'a [Source],
        targets: &[usize],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
        obj_dir: &Path,
    ) -> Result<Self> {
        let resolver = Resolver::new(sources, sigobj);
        let mut found: BTreeMap<usize, (String, Vec<Resolved>)> = BTreeMap::new();
        let mut frontier: Vec<usize> = targets.to_vec();
        while !frontier.is_empty() {
            frontier.retain(|index| !found.contains_key(index));
            frontier.sort_unstable();
            frontier.dedup();
            let hashes = frontier
                .iter()
                .map(|&index| {
                    supported(&sources[index]).and_then(|source| Ok(file_sha256(&source.path)?))
                })
                .collect::<Result<Vec<String>>>()?;
            let requests: Vec<Request> = frontier
                .iter()
                .zip(&hashes)
                .map(|(&index, hash)| Request {
                    source: sources[index].path.clone(),
                    source_hash: hash.clone(),
                    cache: deps_cache_path(obj_dir, &sources[index]),
                })
                .collect();
            let mut next = Vec::new();
            for ((index, hash), deps) in frontier.iter().zip(hashes).zip(analysis.deps(&requests)?)
            {
                let edges = resolver.resolve(*index, &deps)?;
                next.extend(edges.iter().filter_map(Resolved::node));
                found.insert(*index, (hash, edges));
            }
            frontier = next;
        }
        Ok(Self {
            nodes: order(sources, found)?,
        })
    }

    /// Each node's input key, under the given toolchain key.
    pub(crate) fn input_keys(&self, toolchain_key: &str) -> Vec<String> {
        let mut keys: Vec<String> = Vec::with_capacity(self.nodes.len());
        for node in &self.nodes {
            let source = node.source;
            let mut lines = vec![
                "holbuild-action-v1".to_owned(),
                format!("toolchain={toolchain_key}"),
                format!("kind={}", source.kind.name()),
                format!("package={}", source.package),
                format!("logical={}", source.logical),
                format!("source={}", source.relative_path),
                format!("source-sha256={}", node.source_hash),
                "cache=true".to_owned(),
                "always_reexecute=false".to_owned(),
                format!("theory_manifest_version={THEORY_MANIFEST_VERSION}"),
            ];
            lines.extend(node.loads.iter().map(|load| match load {
                Load::Theory(name) => format!("dep=HOL:{name}"),
                Load::Library(name) => format!("dep=HOLLIB:{name}"),
                Load::Node(index) => {
                    let dep = self.nodes[*index].source;
                    format!("dep={}:{}@{}", dep.package, dep.logical, keys[*index])
                }
            }));
            keys.push(sha256_hex(kv::render(&lines)));
        }
        keys
    }
}

/// `.holbuild/obj/<dir>/<name>.uo.deps`, the project's copy of a source's facts.
fn deps_cache_path(obj_dir: &Path, source: &Source) -> PathBuf {
    obj_dir.join(format!("{}.uo.deps", source.relative_stem()))
}

fn supported(source: &Source) -> Result<&Source> {
    match source.kind {
        Kind::Sml => Ok(source),
        Kind::Sig | Kind::TheoryScript => bail!(
            "{}: {} sources are not supported by this build yet",
            source.label(),
            source.kind.name()
        ),
    }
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

/// Numbers the found sources so each comes after what it loads, and sorts
/// each node's loads into Holmake's order.
fn order(
    sources: &[Source],
    found: BTreeMap<usize, (String, Vec<Resolved>)>,
) -> Result<Vec<Node<'_>>> {
    let mut sorted = Vec::with_capacity(found.len());
    let mut state: BTreeMap<usize, bool> = BTreeMap::new();
    for &index in found.keys() {
        visit(
            sources,
            &found,
            index,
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
    let mut found = found;
    sorted
        .iter()
        .map(|index| {
            let (source_hash, resolved) = found
                .remove(index)
                .ok_or_else(|| anyhow!("planned source vanished"))?;
            let mut loads: Vec<Load> = resolved
                .into_iter()
                .map(|load| match load {
                    Resolved::External(load) => load,
                    Resolved::Source(source) => Load::Node(position[&source]),
                })
                .collect();
            loads.sort_by_cached_key(|load| load_order(sources, &sorted, load));
            loads.dedup();
            Ok(Node {
                source: &sources[*index],
                source_hash,
                loads,
            })
        })
        .collect()
}

fn visit(
    sources: &[Source],
    found: &BTreeMap<usize, (String, Vec<Resolved>)>,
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
    let (_, resolved) = found.get(&index).context("planned source without facts")?;
    for dep in resolved.iter().filter_map(Resolved::node) {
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
                1,
                source.package.clone(),
                source.relative_dir().to_owned(),
                source.logical.clone(),
                0,
            )
        }
    }
}

/// Reads a path target's source index, or a logical name's.
pub(crate) fn resolve_targets(
    sources: &[Source],
    roots: &[String],
    targets: &[String],
) -> Result<Vec<usize>> {
    let names: Vec<&str> = if targets.is_empty() {
        roots.iter().map(String::as_str).collect()
    } else {
        targets.iter().map(String::as_str).collect()
    };
    if names.is_empty() {
        return Ok((0..sources.len()).collect());
    }
    names
        .into_iter()
        .map(|target| find_target(sources, target))
        .collect()
}

fn find_target(sources: &[Source], target: &str) -> Result<usize> {
    let is_path = target.contains('/')
        || Path::new(target)
            .extension()
            .is_some_and(|extension| extension == "sml" || extension == "sig");
    if !is_path {
        return sources
            .iter()
            .position(|source| source.logical == target)
            .ok_or_else(|| anyhow!("unknown build target: {target}"));
    }
    let path = fs::canonicalize(target)
        .map_err(|_| anyhow!("build target path is not a known source: {target}"))?;
    sources
        .iter()
        .position(|source| {
            fs::canonicalize(&source.path).is_ok_and(|source_path| source_path == path)
        })
        .ok_or_else(|| anyhow!("build target path is not a known source: {target}"))
}

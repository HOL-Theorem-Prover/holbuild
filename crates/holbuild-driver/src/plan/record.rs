mod catalog;
mod edges;
mod files;
mod format;
mod selection;
mod storage;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::file_sha256;

use crate::analysis::Facts;
use crate::project::Inventory;
use crate::sources::{Observations, Source};
use crate::status::Mode as StatusMode;
use crate::timing;
use crate::toolchain::Toolchain;

use self::catalog::Catalog;
use self::files::Files;
use self::format::{NodeEntry, Record, ToolchainEntry};
use self::selection::{Lookup, Match, Previous};
use self::storage::{Mode, Storage};
use super::inputs::{Expansion, ExpansionKey};
use super::{Node, Plan, ResolvedFact};
use crate::files::{Stamp, Stamped};

pub(crate) struct Session {
    mode: Mode,
    verbose: bool,
    storage: Storage,
    catalog: Catalog,
    previous: Option<Previous>,
    full_reason: String,
    files: Files,
    dependencies_changed: bool,
    generator_ran: bool,
    generator_files: BTreeSet<PathBuf>,
    stale_owner: Option<String>,
    start_ns: i128,
    nodes: BTreeMap<usize, NodeEntry>,
    expansions: BTreeMap<ExpansionKey, Expansion>,
}

struct PreparedRecord {
    storage: Storage,
    record: Record,
}

pub(crate) struct PlanningInputs<'a> {
    pub(crate) sources: &'a [Source],
    pub(crate) targets: &'a [usize],
    pub(crate) target_args: &'a [String],
}

impl Session {
    pub(crate) fn new(
        holbuild: &Path,
        status: StatusMode,
        settings: &[String],
        target_args: &[String],
        start_ns: i128,
    ) -> Result<Self> {
        let mode = Mode::read()?;
        Ok(Self {
            mode,
            verbose: status == StatusMode::Verbose,
            storage: Storage::new(holbuild, settings, target_args)?,
            catalog: Catalog::default(),
            previous: None,
            full_reason: "plan record is off".to_owned(),
            files: Files::new(start_ns),
            dependencies_changed: false,
            generator_ran: false,
            generator_files: BTreeSet::new(),
            stale_owner: None,
            start_ns,
            nodes: BTreeMap::new(),
            expansions: BTreeMap::new(),
        })
    }

    pub(crate) fn restore(
        &mut self,
        inventory: &Inventory,
        resolve: impl Fn(&[Source]) -> Result<Vec<usize>>,
    ) -> Option<(Vec<Source>, Vec<usize>)> {
        if self.mode == Mode::Off {
            return None;
        }
        let lookup = Lookup {
            inventory,
            start: self.start_ns,
            resolve,
        };
        match lookup.find(&self.storage) {
            Match::Found(restored) => {
                self.catalog = restored.catalog;
                self.previous = Some(restored.previous);
                self.files = restored.files;
                Some((restored.sources, restored.targets))
            }
            Match::Missing(reason) => {
                self.full_reason = reason;
                None
            }
        }
    }

    pub(crate) fn discover(&mut self, inventory: &Inventory) -> Result<Vec<Source>> {
        let mut observations = Observations::new((self.mode != Mode::Off).then_some(self.start_ns));
        let sources = timing::detail("build.inventory.construct", || {
            inventory.scan(&mut observations)
        })?;
        if self.mode != Mode::Off {
            self.catalog = Catalog::observe(inventory, &sources, observations.paths);
        }
        Ok(sources)
    }

    pub(crate) fn explain_full(&self) {
        self.say(&format!("full ({})", self.full_reason));
    }

    pub(super) fn observe_generator(
        &mut self,
        generator: crate::project::GeneratorUse,
    ) -> Result<()> {
        self.generator_ran |= generator.ran;
        if self.mode != Mode::Off && !self.generator_ran {
            for path in generator.files {
                self.hash(&path)?;
                self.generator_files.insert(path);
            }
        }
        Ok(())
    }

    pub(super) fn hash(&mut self, path: &Path) -> std::io::Result<String> {
        if self.mode == Mode::Off {
            return file_sha256(path);
        }
        let prior = self
            .previous
            .as_ref()
            .and_then(|previous| previous.record.files.get(path));
        self.files.hash(path, prior)
    }

    pub(super) fn expansion(
        &mut self,
        key: ExpansionKey,
        expand: impl FnOnce() -> Result<Expansion>,
    ) -> Result<Expansion> {
        if self.mode == Mode::Off {
            return expand();
        }
        let cached = self.previous().and_then(|record| {
            let expansion = record.expansions.get(&key)?;
            let dirs_current = expansion.observed.iter().all(|path| {
                record
                    .input_dirs
                    .get(path)
                    .is_some_and(|stat| !stat.racy && Stamp::read(path).ok() == Some(stat.stamp))
            });
            let files_present = || {
                expansion
                    .files
                    .iter()
                    .all(|(_, path)| std::fs::File::open(path).is_ok())
            };
            (dirs_current && files_present()).then(|| expansion.clone())
        });
        let result = if self.generator_ran {
            expand()?
        } else {
            cached.map_or_else(expand, Ok)?
        };
        self.expansions.insert(key, result.clone());
        Ok(result)
    }

    pub(super) fn node(&self, index: usize) -> Option<&NodeEntry> {
        self.previous.as_ref()?.record.nodes.get(&index)
    }

    pub(super) fn reanalysed(&mut self, index: usize, facts: &Facts) {
        self.dependencies_changed |= self.node(index).is_some_and(|node| &node.deps != facts);
    }

    pub(super) fn capture(&mut self, node: &Node<'_>, deps: Facts, edges: Vec<ResolvedFact>) {
        if self.mode == Mode::Off {
            return;
        }
        self.nodes.insert(
            node.source_index,
            NodeEntry {
                hash: node.source_hash().to_owned(),
                key: String::new(),
                extra_key: node.extra_inputs_key.clone(),
                config: node
                    .config()
                    .into_iter()
                    .map(str::to_owned)
                    .chain(
                        node.source_name
                            .as_ref()
                            .map(|name| format!("source-name={name}")),
                    )
                    .collect(),
                deps,
                edges,
            },
        );
    }

    pub(crate) fn keys(&self, plan: &Plan<'_>, toolchain: &Toolchain) -> Vec<String> {
        let previous = self
            .previous()
            .filter(|record| record.action_key == toolchain.action_key && !self.generator_ran);
        plan.keys_with(&toolchain.action_key, |node, keys| {
            let previous = previous?;
            let past = previous.nodes.get(&node.source_index)?;
            let current = &self.nodes[&node.source_index];
            let dependencies_match = node.dependencies().iter().all(|index| {
                let source = plan.nodes[*index].source_index;
                previous
                    .nodes
                    .get(&source)
                    .is_some_and(|prior| prior.key == keys[*index])
            });
            (past.hash == current.hash
                && past.config == current.config
                && past.extra_key == current.extra_key
                && past.edges == current.edges
                && dependencies_match)
                .then(|| past.key.clone())
        })
    }

    pub(crate) fn remember_toolchain(&self, toolchain: &Toolchain) {
        if let Some(record) = self.previous()
            && !record.toolchain.racy
            && Stamp::read(&toolchain.holdir.join("bin/hol")).ok() == Some(record.toolchain.hol)
            && Stamp::read(&toolchain.holdir.join("bin/hol.state")).ok()
                == Some(record.toolchain.state)
        {
            toolchain.remember_exact_key(&record.toolchain.key);
        }
    }

    pub(crate) fn explain(&self, plan: &Plan<'_>, keys: &[String]) {
        let reason = self.previous.as_ref().map_or_else(
            || format!("full ({})", self.full_reason),
            |previous| {
                let changed = plan
                    .nodes
                    .iter()
                    .zip(keys)
                    .filter(|(node, key)| {
                        self.node(node.source_index)
                            .is_none_or(|old| &old.key != *key)
                    })
                    .count();
                let sliced = if previous.sliced {
                    ", sliced from other targets' plan"
                } else {
                    ""
                };
                let deps = if self.dependencies_changed {
                    ", dependencies re-resolved"
                } else {
                    ""
                };
                format!(
                    "from record ({} files rehashed, {changed} keys changed{deps}{sliced})",
                    self.files.rehashed
                )
            },
        );
        if self.generator_ran && self.previous.is_some() {
            self.say("full (a generator ran)");
        } else {
            self.say(&reason);
        }
    }

    pub(crate) fn fallback_reason(&self, plan: &Plan<'_>) -> Option<String> {
        let previous = self.previous()?;
        if self.generator_ran {
            return Some("a generator ran".to_owned());
        }
        for path in generated_sources(plan) {
            let hash = previous.files.get(&path).map(|file| file.hash.as_str());
            if file_sha256(&path).ok().as_deref() != hash || hash.is_none() {
                return Some(format!(
                    "a generated SML source changed: {}",
                    path.display()
                ));
            }
        }
        None
    }

    pub(crate) fn restoring(&self) -> bool {
        self.previous.is_some()
    }

    pub(crate) fn check(&self) -> bool {
        self.mode == Mode::Check && self.previous.is_some() && !self.generator_ran
    }

    fn previous(&self) -> Option<&Record> {
        self.previous.as_ref().map(|previous| &previous.record)
    }

    pub(crate) fn skip_source_owner(&mut self, owner: &str) {
        self.stale_owner = Some(owner.to_owned());
        if self.previous.is_some() {
            self.full_reason = format!("{owner} writes SML sources and is not up to date");
            self.previous = None;
        }
    }

    pub(crate) fn announce_source_owner(&mut self, owner: &str) {
        self.skip_source_owner(owner);
        self.say(&format!("full ({})", self.full_reason));
        self.say(&format!(
            "plan record not written: {owner} writes SML sources and is not up to date"
        ));
    }

    pub(crate) fn restart(&mut self, reason: &str) {
        self.previous = None;
        reason.clone_into(&mut self.full_reason);
        self.nodes.clear();
        self.files = Files::new(self.start_ns);
        self.expansions.clear();
        self.stale_owner = None;
    }

    pub(crate) fn say(&self, message: &str) {
        if self.verbose {
            eprintln!("holbuild: plan: {message}");
        }
    }

    fn input_dirs(&self) -> Result<BTreeMap<PathBuf, Stamped>> {
        self.expansions
            .values()
            .flat_map(|entry| &entry.observed)
            .collect::<BTreeSet<_>>()
            .into_iter()
            .map(|path| {
                let stamp = Stamp::read(path)
                    .map_err(|_| anyhow::anyhow!("cannot stat {}", path.display()))?;
                Ok((
                    path.clone(),
                    Stamped {
                        stamp,
                        racy: stamp.racy_at(self.start_ns),
                    },
                ))
            })
            .collect()
    }

    pub(crate) fn prepare(
        self,
        plan: &Plan<'_>,
        keys: &[String],
        toolchain: &Toolchain,
        settings: &PlanningInputs<'_>,
    ) -> impl FnOnce() + use<> {
        let verbose = self.verbose;
        let prepared = self.snapshot(plan, keys, toolchain, settings);
        move || {
            let result = prepared.and_then(|prepared| {
                if let Some(prepared) = prepared {
                    timing::phase("plan.record.write", || {
                        prepared.storage.write(&prepared.record)
                    })?;
                }
                Ok(())
            });
            if verbose && let Err(error) = result {
                eprintln!("holbuild: plan: plan record not written: {error:#}");
            }
        }
    }

    fn snapshot(
        mut self,
        plan: &Plan<'_>,
        keys: &[String],
        toolchain: &Toolchain,
        settings: &PlanningInputs<'_>,
    ) -> Result<Option<PreparedRecord>> {
        if self.mode == Mode::Off {
            return Ok(None);
        }
        if let Some(owner) = &self.stale_owner {
            self.say(&format!(
                "plan record not written: {owner} writes SML sources and is not up to date"
            ));
            return Ok(None);
        }
        if self.generator_ran {
            self.say("plan record not written: a generator ran");
            return Ok(None);
        }
        for (node, key) in plan.nodes.iter().zip(keys) {
            self.nodes
                .get_mut(&node.source_index)
                .unwrap_or_else(|| unreachable!())
                .key
                .clone_from(key);
        }
        if let Some(gate) = std::env::var_os("HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE") {
            std::fs::read(gate)?;
        }
        self.verify_generators(settings.sources)?;
        for path in generated_sources(plan) {
            self.hash(&path)?;
        }
        self.files
            .settle(|path| self.generator_files.contains(path))?;
        let hol = Stamp::read(&toolchain.holdir.join("bin/hol"))?;
        let state = Stamp::read(&toolchain.holdir.join("bin/hol.state"))?;
        let record = Record {
            fingerprint: self.storage.fingerprint.clone(),
            toolchain: ToolchainEntry {
                racy: hol.racy_at(self.start_ns) || state.racy_at(self.start_ns),
                key: toolchain.exact_key()?.to_owned(),
                hol,
                state,
            },
            action_key: toolchain.action_key.clone(),
            targets: settings.target_args.to_vec(),
            roots: settings.targets.to_vec(),
            input_dirs: self.input_dirs()?,
            expansions: self.expansions,
            packages: self.catalog.packages,
            members: self.catalog.members,
            sources: self.catalog.sources,
            dirs: self.catalog.dirs,
            files: self.files.observed,
            generator_files: self.generator_files,
            nodes: self.nodes,
        };
        if self
            .previous
            .is_some_and(|previous| !previous.sliced && previous.record == record)
        {
            return Ok(None);
        }
        Ok(Some(PreparedRecord {
            storage: self.storage,
            record,
        }))
    }

    fn verify_generators(&mut self, sources: &[Source]) -> Result<()> {
        let mut packages = BTreeSet::new();
        for source in sources {
            let package = &source.package;
            if !packages.insert(&package.name) {
                continue;
            }
            let artifacts = package.obj_dir.parent().unwrap_or(&package.obj_dir);
            let settled = package
                .generators
                .settled(&package.root, artifacts, &package.name);
            if let Some(output) = settled
                .unsettled
                .iter()
                .find(|path| self.files.observed.contains_key(*path))
            {
                anyhow::bail!(
                    "the plan read the output of a generator that would run: {}",
                    output.display()
                );
            }
            for file in settled.files {
                if !self.files.observed.contains_key(&file) {
                    self.hash(&file)?;
                }
                self.generator_files.insert(file);
            }
        }
        Ok(())
    }
}

fn generated_sources<'a>(plan: &'a Plan<'_>) -> impl Iterator<Item = PathBuf> + 'a {
    plan.nodes.iter().flat_map(|node| {
        node.extra_outputs
            .iter()
            .zip(crate::extra_outputs::paths(node))
            .filter(|(output, _)| crate::sources::discoverable_generated_source(output))
            .map(|(_, path)| path)
    })
}

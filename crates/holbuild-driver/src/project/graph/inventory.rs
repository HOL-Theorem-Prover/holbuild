use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Result, bail};

use super::{Graph, Provenance};
use crate::project::{Project, SourceSelection, under};
use crate::sources::{self, Observations, OutputRoot, Package, Source};
use crate::toolchain::Toolchain;

pub(crate) struct Inventory {
    packages: Vec<Entry>,
}

struct Entry {
    selection: SourceSelection,
    package: Arc<Package>,
    fixed: bool,
}

impl Graph<'_> {
    pub(crate) fn inventory(&self, toolchain: &Toolchain) -> Result<Inventory> {
        let toolchain_dir = self.root.root.strip_prefix(&toolchain.holdir).ok();
        let root = self.inventory_entry(
            self.root,
            &self.root.holbuild_dir(),
            toolchain_dir.map(Path::to_owned),
            None,
        );
        let hol = self.implicit_hol(toolchain.holdir.clone())?;
        let hol = self.inventory_entry(
            &hol,
            &hol.artifact_root,
            Some(PathBuf::new()),
            Some(&self.hol_provenance(toolchain)?),
        );
        let entries = self.packages.values().map(|package| {
            self.inventory_entry(
                &package.project,
                &package.project.artifact_root,
                package.toolchain_dir.clone(),
                Some(&package.provenance),
            )
        });
        let packages = std::iter::once(root)
            .chain(std::iter::once(hol))
            .chain(entries)
            .collect();
        Ok(Inventory { packages })
    }

    fn inventory_entry(
        &self,
        project: &Project,
        artifacts: &Path,
        toolchain_dir: Option<PathBuf>,
        provenance: Option<&Provenance>,
    ) -> Entry {
        let extra_outputs =
            provenance.map(|from| OutputRoot::new(artifacts, from.output_identity(&project.root)));
        let fixed = provenance.is_some_and(|from| {
            from.retrieval == "toolchain-cache"
                || from.retrieval.starts_with("declared-git:")
                || from.retrieval.starts_with("alternate-git:")
        });
        let package = Arc::new(Package {
            name: project.name.clone(),
            root: project.root.clone(),
            obj_dir: artifacts.join("obj"),
            actions: Arc::clone(&project.actions),
            generators: Arc::clone(&project.generators),
            generator_diagnostics: self.generator_diagnostics,
            tier: self.tier(project, &mut BTreeSet::new()),
            is_project_root: project.name == self.root.name,
            toolchain_dir,
            extra_outputs,
        });
        Entry {
            selection: project.sources.clone(),
            package,
            fixed,
        }
    }

    pub(crate) fn sources(&self, toolchain: &Toolchain) -> Result<Vec<Source>> {
        self.inventory(toolchain)?
            .scan(&mut Observations::new(None))
    }
}

impl Inventory {
    pub(crate) fn packages(&self) -> impl Iterator<Item = &Arc<Package>> {
        self.packages.iter().map(|entry| &entry.package)
    }

    pub(crate) fn members(&self) -> impl Iterator<Item = PathBuf> + '_ {
        self.packages
            .iter()
            .filter(|entry| entry.package.is_project_root || entry.package.toolchain_dir.is_none())
            .flat_map(|entry| {
                entry
                    .selection
                    .members
                    .iter()
                    .map(|member| under(&entry.package.root, member))
            })
    }

    pub(crate) fn scan(&self, observed: &mut Observations) -> Result<Vec<Source>> {
        let mut sources = Vec::new();
        for entry in &self.packages {
            sources.extend(entry.scan(observed)?);
        }
        sources::order(&mut sources)?;
        Ok(sources)
    }
}

impl Entry {
    fn scan(&self, observed: &mut Observations) -> Result<Vec<Source>> {
        let mut sources = sources::discover(&self.selection, &self.package, observed, self.fixed)?;
        if let Some(outputs) = &self.package.extra_outputs {
            outputs.admit(
                &self.selection,
                &self.package,
                &mut sources,
                observed,
                self.fixed,
            )?;
        }
        for name in self.package.actions.keys() {
            if !sources.iter().any(|source| &source.logical == name) {
                bail!(
                    "action policy references unknown target {}:{name}",
                    self.package.name
                );
            }
        }
        Ok(sources)
    }
}

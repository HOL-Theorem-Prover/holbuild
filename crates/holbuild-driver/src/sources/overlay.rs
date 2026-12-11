use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::Result;

use super::{Filter, Kind, Package, Source, SourceSelection};
use crate::extra_outputs::{clear_package, declaration_problem};
use crate::files::{remove_tree, write_atomic};
use crate::project::under;
use crate::source_directives;

pub(crate) struct OutputRoot {
    root: PathBuf,
    identity: String,
}

impl OutputRoot {
    pub(crate) fn new(artifacts: &Path, identity: String) -> Self {
        Self {
            root: artifacts.join("extra-outputs"),
            identity,
        }
    }

    fn marker(&self) -> PathBuf {
        self.root.with_added_extension("source")
    }

    fn current(&self) -> bool {
        self.root.is_dir()
            && fs::read_to_string(self.marker()).is_ok_and(|text| text == self.identity)
    }

    pub(crate) fn reset(&self, holbuild: &Path, package: &str) -> Result<()> {
        if !self.current() {
            remove_tree(&self.root)?;
            clear_package(holbuild, package)?;
            fs::create_dir_all(&self.root)?;
            write_atomic(&self.marker(), &self.identity)?;
        }
        Ok(())
    }

    pub(crate) fn admit(
        &self,
        selection: &SourceSelection,
        package: &Arc<Package>,
        tree: &mut Vec<Source>,
    ) -> Result<()> {
        if !self.current() {
            return Ok(());
        }
        let filter = Filter {
            selection,
            package,
            root: &self.root,
        };
        let mut found = Vec::new();
        for member in &selection.members {
            let path = under(&self.root, member);
            if path.is_dir() {
                filter.scan(&path, &mut found)?;
            } else if path.is_file() {
                filter.add(&path, &mut found);
            }
        }
        if found.is_empty() {
            return Ok(());
        }
        found.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
        found.dedup_by(|a, b| a.relative_path == b.relative_path);
        let admitted = admissions(tree, &found).ok_or_else(|| anyhow::anyhow!(
            "the extra-output sources of {} that its theories declare depend on one another without settling, under {}",
            package.name, self.root.display(),
        ))?;
        tree.retain(|source| !admitted.contains(&source.relative_path));
        tree.extend(
            found
                .into_iter()
                .filter(|source| admitted.contains(&source.relative_path)),
        );
        Ok(())
    }
}

fn admissions(tree: &[Source], found: &[Source]) -> Option<BTreeSet<String>> {
    let candidates: Vec<_> = found
        .iter()
        .map(|source| source.relative_path.as_str())
        .collect();
    let tree_declarations = theory_declarations(tree, &candidates);
    let output_declarations = theory_declarations(found, &candidates);
    let mut admitted = BTreeSet::new();
    for _ in 0..=found.len() + 1 {
        let offers: BTreeSet<_> = tree_declarations
            .iter()
            .filter(|(source, _)| !admitted.contains(*source))
            .chain(
                output_declarations
                    .iter()
                    .filter(|(source, _)| admitted.contains(*source)),
            )
            .flat_map(|(_, paths)| paths.iter().cloned())
            .collect();
        let next = candidates
            .iter()
            .filter(|name| offers.contains(**name))
            .map(|&name| name.to_owned())
            .collect();
        if next == admitted {
            return Some(admitted);
        }
        admitted = next;
    }
    None
}

fn theory_declarations<'a>(
    sources: &'a [Source],
    candidates: &[&str],
) -> Vec<(&'a str, Vec<String>)> {
    sources
        .iter()
        .filter(|source| {
            source.kind == Kind::TheoryScript
                && candidates
                    .iter()
                    .any(|name| Path::new(name).starts_with(source.relative_dir()))
        })
        .filter_map(|source| {
            let text = fs::read_to_string(&source.path).ok()?;
            let dir = Path::new(source.relative_dir());
            let outputs = source_directives::extra_outputs(&text)
                .into_iter()
                .filter(|path| declaration_problem(path).is_none())
                .map(|path| under(dir, &path).to_string_lossy().into_owned())
                .collect();
            Some((source.relative_path.as_str(), outputs))
        })
        .collect()
}

pub(crate) fn discoverable_generated_source(declaration: &str) -> bool {
    let mut components = declaration.rsplit('/');
    let file = components.next().unwrap_or_default();
    Path::new(file)
        .extension()
        .is_some_and(|ext| ext == "sml" || ext == "sig")
        && !file.starts_with('.')
        && !components.any(|part| part.starts_with('.') || part == "_build")
}

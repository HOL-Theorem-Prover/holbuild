use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};

use crate::extra_outputs;
use crate::project::{under, wildcard_match};
use crate::sources::{Kind, Source};

use super::{Expansion, Input};

pub(in crate::plan) struct Declarations<'a> {
    sources: &'a [Source],
    directories: BTreeMap<(&'a str, PathBuf), Vec<Declaration<'a>>>,
}

struct Declaration<'a> {
    script: &'a Source,
    outputs: Vec<PathBuf>,
}

impl<'a> Declarations<'a> {
    pub(in crate::plan) fn new(sources: &'a [Source]) -> Self {
        Self {
            sources,
            directories: BTreeMap::new(),
        }
    }

    fn observe(
        &mut self,
        source: &'a Source,
        relative: &Path,
        observed: &mut Vec<PathBuf>,
    ) -> bool {
        let Some(parent) = relative.parent() else {
            return false;
        };
        let mut declared = false;
        for dir in parent.ancestors() {
            let scripts = self
                .directories
                .entry((&source.package.name, dir.to_owned()))
                .or_insert_with(|| {
                    self.sources
                        .iter()
                        .filter(|script| {
                            script.kind == Kind::TheoryScript
                                && script.package.name == source.package.name
                                && Path::new(script.relative_dir()) == dir
                        })
                        .map(|script| Declaration {
                            script,
                            outputs: extra_outputs::declarations(script).collect(),
                        })
                        .collect()
                });
            for entry in scripts {
                observed.push(entry.script.path.clone());
                declared |= entry.outputs.iter().any(|output| output == relative);
            }
        }
        declared
    }
}

pub(super) struct Overlay<'input, 'a, 'b> {
    input: &'input Input<'a, 'b>,
    root: &'a crate::sources::OutputRoot,
    base: PathBuf,
    direct: bool,
}

impl<'input, 'a, 'b> Overlay<'input, 'a, 'b> {
    pub(super) fn find(
        input: &'input Input<'a, 'b>,
        declarations: &mut Declarations<'a>,
    ) -> Option<Self> {
        let root = input.source.package.extra_outputs.as_ref()?;
        if Path::new(input.path).is_absolute() {
            return None;
        }
        let base = root.path().join(input.dir);
        let direct = !input.path.contains(['*', '?'])
            && !under(&base, input.path).is_dir()
            && declarations.observe(
                input.source,
                &under(Path::new(input.dir), input.path),
                &mut Vec::new(),
            );
        Some(Self {
            input,
            root,
            base,
            direct,
        })
    }

    pub(super) fn fixed_base(&self) -> Option<&Path> {
        self.direct.then_some(self.base.as_path())
    }

    pub(super) fn expand(
        &self,
        tree: &Path,
        declarations: &mut Declarations<'a>,
    ) -> Result<Expansion> {
        let current = self.root.current();
        if self.direct {
            if !current {
                let path = under(&self.base, self.input.path);
                bail!("extra dependency not found: {}", path.display());
            }
            let mut expansion = self.input.expand(&self.base)?;
            expansion.observed.push(self.root.marker());
            return Ok(expansion);
        }
        let mut overlay = self.walk(current, tree)?;
        self.retain_declared(&mut overlay, declarations, true);

        let tree_path = if self.input.path.contains(['*', '?']) {
            tree.to_owned()
        } else {
            under(tree, self.input.path)
        };
        let mut merged = if overlay.files.is_empty() || tree_path.exists() {
            self.input.expand(tree)?
        } else {
            Expansion {
                observed: vec![existing_dir(&tree_path)],
                ..Expansion::default()
            }
        };
        self.retain_declared(&mut merged, declarations, false);
        merged.files.extend(overlay.files);
        merged.observed.extend(overlay.observed);
        merged.files.sort_unstable();
        merged.observed.sort_unstable();
        merged.observed.dedup();
        Ok(merged)
    }

    fn walk(&self, current: bool, tree: &Path) -> Result<Expansion> {
        let mut expansion = Expansion::default();
        let marker = self.root.marker();
        expansion.observed.push(if marker.is_file() {
            marker
        } else {
            existing_dir(self.root.path())
        });
        if !current {
            return Ok(expansion);
        }
        let decl = self.input.path;
        if decl.contains(['*', '?']) {
            if self.base.is_dir() {
                expansion.walk(&self.base, "")?;
                expansion
                    .files
                    .retain(|(relative, _)| wildcard_match(decl.as_bytes(), relative.as_bytes()));
            } else {
                expansion.observed.push(existing_dir(&self.base));
            }
        } else {
            let path = under(&self.base, decl);
            if path.is_dir() {
                expansion.walk(&path, decl)?;
            } else if under(tree, decl).is_dir() {
                expansion.observed.push(existing_dir(&path));
            }
        }
        Ok(expansion)
    }

    fn retain_declared(
        &self,
        expansion: &mut Expansion,
        declarations: &mut Declarations<'a>,
        outputs: bool,
    ) {
        expansion.files.retain(|(relative, _)| {
            let path = under(Path::new(self.input.dir), relative);
            let declared = declarations.observe(self.input.source, &path, &mut expansion.observed);
            if outputs {
                declared
            } else {
                !declared || self.root.path().join(path).is_dir()
            }
        });
    }
}

fn existing_dir(path: &Path) -> PathBuf {
    path.ancestors()
        .find(|path| path.is_dir())
        .unwrap_or(path)
        .to_owned()
}

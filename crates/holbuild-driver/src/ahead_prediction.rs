use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};

use crate::outputs::hol_objs_copy;
use crate::theory_keys::{dat_header, parse_dat_parent_hashes};

pub(crate) struct Predictor<'a> {
    cwd: &'a Path,
    holdir: &'a Path,
    loaded: BTreeSet<String>,
    path: Vec<PathBuf>,
    parents: BTreeMap<String, Vec<String>>,
}

impl<'a> Predictor<'a> {
    pub(crate) fn new(cwd: &'a Path, holdir: &'a Path, report: &str) -> Self {
        let path = std::iter::once(cwd.to_owned())
            .chain(
                report
                    .lines()
                    .filter_map(|line| line.strip_prefix("path "))
                    .map(|dir| cwd.join(dir)),
            )
            .collect();
        Self {
            cwd,
            holdir,
            loaded: report
                .lines()
                .filter_map(|line| line.strip_prefix("loaded "))
                .map(str::to_owned)
                .collect(),
            path,
            parents: BTreeMap::new(),
        }
    }

    pub(crate) fn load_names(
        &mut self,
        logical: &str,
        loads: Vec<String>,
        source: &str,
    ) -> Result<Vec<String>> {
        let mut visited = BTreeMap::new();
        for entry in loads {
            self.visit(&mut visited, &entry)?;
        }
        let wanted = self
            .loaded
            .iter()
            .map(|name| (name.as_str(), name.as_str()))
            .chain(
                visited
                    .iter()
                    .map(|(name, path)| (name.as_str(), path.as_str())),
            )
            .filter(|(name, _)| name.ends_with("Theory"))
            .collect::<Vec<_>>();
        let mut parents = std::mem::take(&mut self.parents);
        for (name, stem) in &wanted {
            parents
                .entry((*name).to_owned())
                .or_insert_with(|| self.theory_parents(stem));
        }
        let theories = wanted
            .into_iter()
            .map(|(name, _)| name)
            .filter(|name| parents.get(*name).is_some_and(|known| !known.is_empty()))
            .collect::<BTreeSet<_>>();
        let mut inherited = BTreeSet::new();
        for name in &theories {
            Self::ancestors(&parents, &mut inherited, name);
        }
        let fringe = theories
            .into_iter()
            .filter(|name| !inherited.contains(name))
            .map(str::to_owned)
            .collect::<Vec<_>>();
        parents.insert(logical.to_owned(), fringe.clone());
        self.parents = parents;
        Ok(fringe
            .into_iter()
            .chain(literal_ml_dependencies(source))
            .collect())
    }

    fn visit(&self, visited: &mut BTreeMap<String, String>, entry: &str) -> Result<()> {
        if matches!(
            Path::new(entry)
                .extension()
                .and_then(std::ffi::OsStr::to_str),
            Some("sml" | "sig")
        ) {
            return Ok(());
        }
        let path = entry.strip_prefix("$(HOLDIR)").map_or_else(
            || entry.to_owned(),
            |relative| format!("{}{relative}", self.holdir.display()),
        );
        let name = Path::new(&path)
            .file_name()
            .unwrap_or_default()
            .to_string_lossy();
        if self.loaded.contains(name.as_ref()) || visited.contains_key(name.as_ref()) {
            return Ok(());
        }
        visited.insert(name.into_owned(), path.clone());
        for ext in ["ui", "uo"] {
            let manifest = self
                .manifest(&path, ext)
                .ok_or_else(|| anyhow!("no load manifest {path}.{ext}"))?;
            for dependency in fs::read_to_string(manifest)?
                .lines()
                .filter(|line| !line.is_empty())
            {
                self.visit(visited, dependency)?;
            }
        }
        Ok(())
    }

    fn manifest(&self, name: &str, extension: &str) -> Option<PathBuf> {
        let file = format!("{name}.{extension}");
        let at = |directory: &Path| {
            let path = directory.join(&file);
            let remapped = hol_objs_copy(&path);
            [path, remapped]
                .into_iter()
                .find(|candidate| candidate.is_file())
        };
        if Path::new(name).is_absolute() {
            at(self.cwd)
        } else {
            self.path.iter().find_map(|dir| at(dir))
        }
    }

    fn theory_parents(&self, stem: &str) -> Vec<String> {
        self.manifest(stem, "uo")
            .and_then(|path| path.canonicalize().ok())
            .and_then(|path| dat_header(&path.with_extension("dat")).ok())
            .map_or_else(Vec::new, |header| {
                parse_dat_parent_hashes(&header)
                    .into_keys()
                    .map(|name| format!("{name}Theory"))
                    .collect()
            })
    }

    fn ancestors<'b>(
        parents: &'b BTreeMap<String, Vec<String>>,
        inherited: &mut BTreeSet<&'b str>,
        name: &str,
    ) {
        if let Some(known) = parents.get(name) {
            for ancestor in known {
                if inherited.insert(ancestor) {
                    Self::ancestors(parents, inherited, ancestor);
                }
            }
        }
    }
}

fn literal_ml_dependencies(source: &str) -> impl Iterator<Item = String> + '_ {
    source
        .match_indices("add_ML_dependency")
        .filter_map(|(offset, call)| {
            let after = source[offset + call.len()..].trim_start();
            let quoted = after.strip_prefix('"')?;
            Some(
                quoted
                    .split_once('"')
                    .map_or(quoted, |(name, _)| name)
                    .to_owned(),
            )
        })
}

#[cfg(test)]
mod tests {
    use super::literal_ml_dependencies;

    #[test]
    fn predicts_only_literal_extra_loads() {
        let source = r#"val _ = add_ML_dependency "A";
            val _ = add_ML_dependency ("C" ^ lib);
            val _ = add_ML_dependency  "B";"#;
        assert_eq!(
            literal_ml_dependencies(source).collect::<Vec<_>>(),
            ["A", "B"]
        );
    }
}

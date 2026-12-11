use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::file_sha256;

use crate::analysis::Facts;
use crate::project::{under, wildcard_match};
use crate::sources::Source;

pub(crate) struct PlannedInput {
    pub(crate) path: PathBuf,
    pub(crate) target: String,
    pub(crate) sha256: String,
}

pub(super) struct Inputs {
    pub(super) lines: Vec<String>,
    pub(super) files: Vec<PlannedInput>,
    pub(super) extra_outputs: Vec<String>,
}

pub(super) fn collect(source: &Source, facts: &Facts) -> Result<Inputs> {
    let rules = source.rules();
    let mut lines = Vec::new();
    let mut manifest_files = Vec::new();
    let mut source_files = Vec::new();
    if let Some(rules) = rules {
        lines.extend(rules.deps.iter().map(|name| format!("declared_dep={name}")));
        lines.extend(
            rules
                .loads
                .iter()
                .map(|name| format!("declared_load={name}")),
        );
        for input in &rules.inputs {
            Input {
                source,
                dir: "",
                path: input,
                label: "extra_dep",
            }
            .append(&mut lines, &mut manifest_files)?;
        }
    }
    for input in &facts.extra_deps {
        Input {
            source,
            dir: source.relative_dir(),
            path: input,
            label: "source_extra_dep",
        }
        .append(&mut lines, &mut source_files)?;
    }
    lines.extend(
        facts
            .extra_outputs
            .iter()
            .map(|path| format!("source_extra_output={path}")),
    );
    source_files.extend(manifest_files);
    Ok(Inputs {
        lines,
        files: source_files,
        extra_outputs: facts.extra_outputs.iter().cloned().collect(),
    })
}

struct Input<'a> {
    source: &'a Source,
    dir: &'a str,
    path: &'a str,
    label: &'static str,
}

impl Input<'_> {
    fn append(&self, lines: &mut Vec<String>, staged: &mut Vec<PlannedInput>) -> Result<()> {
        let root = &self.source.package.root;
        let base = root.join(self.dir);
        let path = under(&base, self.path);
        let glob = self.path.contains(['*', '?']);
        self.source.prepare_inputs(|output| {
            let full = root.join(output);
            if glob {
                full.strip_prefix(&base).is_ok_and(|rel| {
                    let rel = rel.to_string_lossy();
                    !hidden_state(Path::new(rel.as_ref()))
                        && wildcard_match(self.path.as_bytes(), rel.as_bytes())
                })
            } else {
                full.strip_prefix(&path).is_ok_and(|rel| !hidden_state(rel))
            }
        })?;
        let mut files = Vec::new();
        if glob {
            walk(&base, "", &mut files)?;
            files.retain(|(relative, _)| wildcard_match(self.path.as_bytes(), relative.as_bytes()));
        } else if path.is_dir() {
            walk(&path, self.path, &mut files)?;
        } else if path.is_file() {
            files.push((self.path.to_owned(), path));
        } else {
            bail!("extra dependency not found: {}", path.display());
        }
        let label = self.label;
        lines.push(format!("{label}_decl={}", self.path));
        files.sort_by(|left, right| left.0.cmp(&right.0));
        for (relative, path) in files {
            let hash = file_sha256(&path)?;
            lines.push(format!("{label}={relative}@{hash}"));
            let target = if Path::new(&relative).is_absolute() || self.dir.is_empty() {
                relative
            } else {
                path.strip_prefix(root).map_or_else(
                    |_| {
                        Path::new(self.dir)
                            .join(&relative)
                            .to_string_lossy()
                            .into_owned()
                    },
                    |relative| relative.to_string_lossy().into_owned(),
                )
            };
            staged.push(PlannedInput {
                path,
                target,
                sha256: hash,
            });
        }
        Ok(())
    }
}

fn hidden_state(relative: &Path) -> bool {
    relative
        .components()
        .any(|part| part.as_os_str() == ".holbuild")
}

fn walk(path: &Path, relative: &str, files: &mut Vec<(String, PathBuf)>) -> Result<()> {
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == ".holbuild" {
            continue;
        }
        let child = entry.path();
        let relative = Path::new(relative)
            .join(name)
            .to_string_lossy()
            .into_owned();
        if child.is_dir() {
            walk(&child, &relative, files)?;
        } else if child.is_file() {
            files.push((relative, child));
        }
    }
    Ok(())
}

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::{file_sha256, sha256_hex};

use crate::analysis::Facts;
use crate::kv;
use crate::project::{under, wildcard_match};
use crate::sources::Source;

pub(crate) struct StagedInput {
    pub(crate) from: PathBuf,
    pub(crate) relative: Option<PathBuf>,
    pub(crate) declared: String,
    pub(crate) sha256: String,
}

pub(super) struct Inputs {
    pub(super) lines: Vec<String>,
    pub(super) staged: Vec<StagedInput>,
    pub(super) key: Option<String>,
    pub(super) extra_outputs: Vec<String>,
}

fn declared_inputs<'a>(source: &'a Source, facts: &'a Facts) -> impl Iterator<Item = Input<'a>> {
    source
        .rules()
        .into_iter()
        .flat_map(|rules| &rules.inputs)
        .map(|path| Input {
            source,
            dir: "",
            path,
            label: "extra_dep",
        })
        .chain(facts.extra_deps.iter().map(|path| Input {
            source,
            dir: source.relative_dir(),
            path,
            label: "source_extra_dep",
        }))
}

pub(super) fn prepare(source: &Source, facts: &Facts) -> Result<()> {
    declared_inputs(source, facts).try_for_each(|input| input.prepare())
}

pub(super) fn collect(source: &Source, facts: &Facts) -> Result<Inputs> {
    let rules = source.rules();
    let mut lines = Vec::new();
    let mut inputs = Vec::new();
    let mut source_files = Vec::new();
    let mut manifest_files = Vec::new();
    if let Some(rules) = rules {
        lines.extend(rules.deps.iter().map(|name| format!("declared_dep={name}")));
        lines.extend(
            rules
                .loads
                .iter()
                .map(|name| format!("declared_load={name}")),
        );
    }
    for input in declared_inputs(source, facts) {
        let files = if input.label == "source_extra_dep" {
            &mut source_files
        } else {
            &mut manifest_files
        };
        input.append(&mut inputs, files)?;
    }
    let key = extra_inputs_key(inputs.iter().map(String::as_str));
    lines.extend(inputs);
    lines.extend(
        facts
            .extra_outputs
            .iter()
            .map(|path| format!("source_extra_output={path}")),
    );
    source_files.extend(manifest_files);
    Ok(Inputs {
        lines,
        staged: source_files,
        key,
        extra_outputs: facts.extra_outputs.iter().cloned().collect(),
    })
}

pub(crate) fn extra_inputs_key<'a>(lines: impl IntoIterator<Item = &'a str>) -> Option<String> {
    let inputs = lines
        .into_iter()
        .filter(|line| {
            line.split_once('=').is_some_and(|(key, _)| {
                matches!(
                    key,
                    "extra_dep" | "extra_dep_decl" | "source_extra_dep" | "source_extra_dep_decl"
                )
            })
        })
        .collect::<Vec<_>>();
    (!inputs.is_empty())
        .then(|| sha256_hex(format!("holbuild-extra-inputs-v1\n{}", kv::render(&inputs))))
}

struct Input<'a> {
    source: &'a Source,
    dir: &'a str,
    path: &'a str,
    label: &'static str,
}

impl Input<'_> {
    fn prepare(&self) -> Result<()> {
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
        })
    }

    fn append(&self, lines: &mut Vec<String>, staged: &mut Vec<StagedInput>) -> Result<()> {
        let root = &self.source.package.root;
        let base = root.join(self.dir);
        let path = under(&base, self.path);
        let glob = self.path.contains(['*', '?']);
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
        let start = lines.len();
        for (declared, path) in files {
            let hash = file_sha256(&path)?;
            lines.push(format!("{label}={declared}@{hash}"));
            let target = under(&base, &declared);
            let relative = if Path::new(&declared).is_absolute() {
                None
            } else {
                target.strip_prefix(root).ok().map(Path::to_owned)
            };
            staged.push(StagedInput {
                from: path,
                relative,
                declared,
                sha256: hash,
            });
        }
        lines[start..].sort_unstable();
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

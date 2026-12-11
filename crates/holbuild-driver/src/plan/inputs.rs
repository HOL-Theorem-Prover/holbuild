mod overlay;

pub(super) use overlay::Declarations;

use std::fs;
use std::ops::Range;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::{file_sha256, sha256_hex};

use crate::analysis::Facts;
use crate::kv;
use crate::project::{under, wildcard_match};
use crate::sources::Source;

use self::overlay::Overlay;
use super::PlanRecord;

pub(crate) struct StagedInput {
    pub(crate) from: PathBuf,
    pub(crate) relative: Option<PathBuf>,
    pub(crate) declared: String,
    pub(crate) sha256: String,
}

pub(super) struct Inputs {
    pub(super) lines: Vec<String>,
    pub(super) input_lines: Range<usize>,
    pub(super) staged: Vec<StagedInput>,
    pub(super) key: Option<String>,
    pub(super) extra_outputs: Vec<String>,
}

fn declared_inputs<'a, 'b>(
    source: &'a Source,
    facts: &'b Facts,
) -> impl Iterator<Item = Input<'a, 'b>>
where
    'a: 'b,
{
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

pub(super) fn prepare<'a>(
    source: &'a Source,
    facts: &Facts,
    declarations: &mut Declarations<'a>,
    mut observe: impl FnMut(crate::project::GeneratorUse) -> Result<()>,
) -> Result<()> {
    for input in declared_inputs(source, facts) {
        if Overlay::find(&input, declarations).is_none_or(|overlay| overlay.fixed_base().is_none())
        {
            observe(input.prepare()?)?;
        }
    }
    Ok(())
}

pub(super) fn collect<'a>(
    source: &'a Source,
    facts: &Facts,
    declarations: &mut Declarations<'a>,
    mut record: Option<&mut PlanRecord>,
) -> Result<Inputs> {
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
        input.append(&mut inputs, files, declarations, record.as_deref_mut())?;
    }
    let key = extra_inputs_key(inputs.iter().map(String::as_str));
    let input_lines = lines.len()..lines.len() + inputs.len();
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
        input_lines,
        staged: source_files,
        key,
        extra_outputs: facts.extra_outputs.iter().cloned().collect(),
    })
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct ExpansionKey {
    pub(super) package: String,
    pub(super) base: PathBuf,
    pub(super) declaration: String,
}

#[derive(Clone, Default, PartialEq, Eq)]
pub(super) struct Expansion {
    pub(super) files: Vec<(String, PathBuf)>,
    pub(super) observed: Vec<PathBuf>,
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

struct Input<'a, 'b> {
    source: &'a Source,
    dir: &'a str,
    path: &'b str,
    label: &'static str,
}

impl<'a> Input<'a, '_> {
    fn prepare(&self) -> Result<crate::project::GeneratorUse> {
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

    fn append(
        &self,
        lines: &mut Vec<String>,
        staged: &mut Vec<StagedInput>,
        declarations: &mut Declarations<'a>,
        mut record: Option<&mut PlanRecord>,
    ) -> Result<()> {
        let root = &self.source.package.root;
        let base = root.join(self.dir);
        let overlay = Overlay::find(self, declarations);
        let mut expand = || match &overlay {
            Some(overlay) => overlay.expand(&base, declarations),
            None => self.expand(&base),
        };
        let files = if let Some(record) = record.as_deref_mut() {
            let key = ExpansionKey {
                package: self.source.package.name.clone(),
                base: overlay
                    .as_ref()
                    .and_then(Overlay::fixed_base)
                    .unwrap_or(&base)
                    .to_owned(),
                declaration: self.path.to_owned(),
            };
            record.expansion(key, expand)?.files
        } else {
            expand()?.files
        };
        let label = self.label;
        lines.push(format!("{label}_decl={}", self.path));
        let start = lines.len();
        for (declared, path) in files {
            let hash = record
                .as_deref_mut()
                .map_or_else(|| file_sha256(&path), |record| record.hash(&path))?;
            lines.push(format!("{label}={declared}@{hash}"));
            let target = under(&base, &declared);
            let (relative, declared) = if Path::new(&declared).is_absolute() {
                (None, declared)
            } else if let Ok(relative) = target.strip_prefix(root) {
                (Some(relative.to_owned()), declared)
            } else {
                (
                    None,
                    relative_to(root, &target).to_string_lossy().into_owned(),
                )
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

    fn expand(&self, base: &Path) -> Result<Expansion> {
        let path = under(base, self.path);
        let mut expansion = Expansion::default();
        if self.path.contains(['*', '?']) {
            expansion.walk(base, "")?;
            expansion
                .files
                .retain(|(relative, _)| wildcard_match(self.path.as_bytes(), relative.as_bytes()));
        } else if path.is_dir() {
            expansion.walk(&path, self.path)?;
        } else if readable(&path) {
            expansion.files.push((self.path.to_owned(), path));
        } else {
            bail!("extra dependency not found: {}", path.display());
        }
        expansion.files.sort_unstable();
        expansion.observed.sort_unstable();
        Ok(expansion)
    }
}

fn relative_to(root: &Path, target: &Path) -> PathBuf {
    root.ancestors()
        .enumerate()
        .find_map(|(levels, ancestor)| {
            let rest = target.strip_prefix(ancestor).ok()?;
            let mut relative: PathBuf = std::iter::repeat_n("..", levels).collect();
            relative.push(rest);
            Some(relative)
        })
        .unwrap_or_else(|| target.to_owned())
}

fn hidden_state(relative: &Path) -> bool {
    relative
        .components()
        .any(|part| part.as_os_str() == ".holbuild")
}

impl Expansion {
    fn walk(&mut self, path: &Path, relative: &str) -> Result<()> {
        self.observed.push(path.to_owned());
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
                self.walk(&child, &relative)?;
            } else if readable(&child) {
                self.files.push((relative, child));
            } else {
                self.observed.push(child);
            }
        }
        Ok(())
    }
}

fn readable(path: &Path) -> bool {
    path.is_file() && fs::File::open(path).is_ok()
}

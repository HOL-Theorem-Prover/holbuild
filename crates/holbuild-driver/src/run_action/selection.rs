use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use anyhow::{Result, bail};

use crate::plan::Plan;
use crate::sources::{Kind, Source};
use crate::theory_specs::label;

pub(super) enum Context {
    Hol(String),
    Project(usize),
}

pub(super) enum Library {
    Hol(String),
    Project(usize),
}

pub(super) struct Selection {
    pub(super) contexts: Vec<Context>,
    pub(super) libraries: Vec<Library>,
}

impl Selection {
    pub(super) fn read(
        targets: &[String],
        loads: &[String],
        sigobj: &Path,
        sources: &[Source],
    ) -> Result<Self> {
        let mut contexts = Vec::new();
        for target in targets {
            if target == "hol:*" {
                contexts.extend(hol_theories(sigobj)?.into_iter().map(Context::Hol));
            } else if let Some(name) = target.strip_prefix("hol:")
                && let Some(theory) = hol_theory(sigobj, name)
            {
                contexts.push(Context::Hol(theory));
            } else {
                contexts.push(Context::Project(project_index(
                    sources,
                    target,
                    Kind::TheoryScript,
                )?));
            }
        }
        let libraries = loads
            .iter()
            .map(|name| {
                if !name.contains([':', '/', '\\']) && sigobj.join(format!("{name}.uo")).is_file() {
                    return Ok(Library::Hol(name.clone()));
                }
                Ok(Library::Project(project_index(sources, name, Kind::Sml)?))
            })
            .collect::<Result<_>>()?;
        Ok(Self {
            contexts,
            libraries,
        })
    }

    pub(super) fn indices(&self) -> Vec<usize> {
        self.contexts
            .iter()
            .filter_map(|context| match context {
                Context::Hol(_) => None,
                Context::Project(index) => Some(*index),
            })
            .chain(self.libraries.iter().filter_map(|library| match library {
                Library::Hol(_) => None,
                Library::Project(index) => Some(*index),
            }))
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect()
    }

    pub(super) fn into_plan(self, sources: &[Source], plan: &Plan<'_>, closure: bool) -> Self {
        let locate = |source_index| {
            let source: &Source = &sources[source_index];
            plan.nodes
                .iter()
                .position(|node| std::ptr::eq(node.source, source))
                .expect("project source selected for run planning")
        };
        let mut contexts: Vec<_> = self
            .contexts
            .into_iter()
            .map(|context| match context {
                Context::Hol(name) => Context::Hol(name),
                Context::Project(index) => Context::Project(locate(index)),
            })
            .collect();
        if closure {
            let dependencies: Vec<_> = contexts
                .iter()
                .filter_map(|context| match context {
                    Context::Hol(_) => None,
                    Context::Project(index) => Some(plan.dependency_order(&plan.nodes[*index])),
                })
                .flatten()
                .filter_map(|index| {
                    (plan.nodes[index].source.kind == Kind::TheoryScript)
                        .then_some(Context::Project(index))
                })
                .collect();
            contexts.extend(dependencies);
        }
        let mut seen = BTreeSet::new();
        contexts.retain(|context| seen.insert(context.label(plan)));
        let libraries = self
            .libraries
            .into_iter()
            .map(|library| match library {
                Library::Hol(name) => Library::Hol(name),
                Library::Project(index) => Library::Project(locate(index)),
            })
            .collect();
        Self {
            contexts,
            libraries,
        }
    }
}

impl Context {
    pub(super) fn label(&self, plan: &Plan<'_>) -> String {
        match self {
            Self::Hol(theory) => format!("HOL:{theory}"),
            Self::Project(index) => label(plan.nodes[*index].source),
        }
    }
}

fn hol_theories(sigobj: &Path) -> Result<Vec<String>> {
    let mut theories = fs::read_dir(sigobj)?
        .filter_map(|entry| {
            entry
                .ok()
                .and_then(|entry| entry.file_name().into_string().ok())
        })
        .filter_map(|name| {
            name.strip_suffix(".uo")
                .filter(|name| is_theory(name))
                .map(str::to_owned)
        })
        .collect::<Vec<_>>();
    theories.sort_unstable();
    Ok(theories)
}

fn hol_theory(sigobj: &Path, name: &str) -> Option<String> {
    let logical = if is_theory(name) {
        name.to_owned()
    } else {
        format!("{name}Theory")
    };
    (!name.is_empty()
        && !name.contains(['/', ':', '\\'])
        && sigobj.join(format!("{logical}.uo")).is_file())
    .then_some(logical)
}

fn is_theory(name: &str) -> bool {
    name.len() > "Theory".len() && name.ends_with("Theory")
}

fn project_index(sources: &[Source], wanted: &str, kind: Kind) -> Result<usize> {
    let (package, logical) = wanted
        .split_once(':')
        .map_or((None, wanted), |(package, name)| (Some(package), name));
    let mut found = sources.iter().enumerate().filter(|(_, source)| {
        source.logical == logical
            && source.kind == kind
            && package.is_none_or(|name| name == source.package.name)
    });
    let Some((index, _)) = found.next() else {
        let kind = if kind == Kind::TheoryScript {
            "theory"
        } else {
            "library"
        };
        bail!("run-action: {wanted} is not a {kind} of the project");
    };
    if found.next().is_some() {
        bail!("run-action: several packages have {logical}; name it as PACKAGE:{logical}");
    }
    Ok(index)
}

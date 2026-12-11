use std::collections::BTreeMap;

use anyhow::{Context, Result, bail};

use super::Project;
use crate::analysis::Analysis;
use crate::plan::{Plan, Sigobj};
use crate::sources::{Kind, Source};
use crate::targets::Selection;

pub(crate) struct TacticTimeouts {
    default: Option<f64>,
    by_path: BTreeMap<String, Option<f64>>,
}

impl TacticTimeouts {
    pub(crate) fn for_project(
        project: &Project,
        sources: &[Source],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
        proof_steps: bool,
    ) -> Result<Self> {
        let validated: Result<_> = (|| {
            let default = timeout(project.tactic_timeout.unwrap_or(2.5))?;
            let entries = project.theory_timeouts(sources)?;
            Ok((default, entries))
        })();
        let (default, overrides) =
            validated.with_context(|| project.manifest_path().display().to_string())?;
        let mut by_path = if proof_steps {
            Self::root_constraints(project, sources, analysis, sigobj, default)?
        } else {
            BTreeMap::new()
        };
        by_path.extend(overrides);
        Ok(Self { default, by_path })
    }

    pub(crate) fn covers_roots(
        project: &Project,
        sources: &[Source],
        plan: &Plan<'_>,
    ) -> Result<bool> {
        let selection = Self::selection(project, sources);
        for root in project.sources.root_tactic_timeouts.keys() {
            let name = selection.root_name(root)?;
            if !plan.nodes.iter().any(|node| node.source.logical == name) {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn selection<'a>(project: &'a Project, sources: &'a [Source]) -> Selection<'a> {
        Selection {
            sources,
            package_name: &project.name,
            package_root: &project.root,
            rules: &project.sources,
        }
    }

    fn root_constraints(
        project: &Project,
        sources: &[Source],
        analysis: &Analysis<'_>,
        sigobj: &Sigobj<'_>,
        default: Option<f64>,
    ) -> Result<BTreeMap<String, Option<f64>>> {
        let roots = &project.sources.root_tactic_timeouts;
        if roots.is_empty() {
            return Ok(BTreeMap::new());
        }
        let selection = Self::selection(project, sources);
        let mut budgets: BTreeMap<String, Option<f64>> = BTreeMap::new();
        for (root, &seconds) in roots {
            budgets
                .entry(selection.root_name(root)?)
                .and_modify(|previous| *previous = minimum(*previous, seconds))
                .or_insert(seconds);
        }
        let indices = selection.indices(budgets.keys().cloned().collect(), None)?;
        let entries = Plan::new(sources, &indices, analysis, sigobj)?;
        let mut limits = BTreeMap::new();
        for node in entries.nodes.iter().filter(|node| node.target) {
            let limit = minimum(default, budgets[&node.source.logical]);
            for source in entries
                .dependency_order(node)
                .into_iter()
                .map(|index| entries.nodes[index].source)
                .chain(std::iter::once(node.source))
                .filter(|source| source.package.name == project.name)
            {
                let current = limits
                    .entry(source.relative_path.clone())
                    .or_insert(default);
                *current = minimum(*current, limit);
            }
        }
        Ok(limits)
    }

    pub(crate) fn of(&self, source: &Source, root: bool) -> Option<f64> {
        if root {
            self.by_path
                .get(&source.relative_path)
                .copied()
                .unwrap_or(self.default)
        } else {
            self.default
        }
    }
}

impl Project {
    fn theory_timeouts(&self, sources: &[Source]) -> Result<BTreeMap<String, Option<f64>>> {
        let root = sources
            .iter()
            .filter(|source| source.package.name == self.name);
        let mut overrides = BTreeMap::new();
        for (name, &seconds) in &self.theory_tactic_timeouts {
            let source = theory_source(root.clone(), name)?;
            if overrides
                .insert(source.relative_path.clone(), timeout(seconds)?)
                .is_some()
            {
                bail!(
                    "build.theory_tactic_timeouts references {} more than once",
                    source.logical
                );
            }
        }
        Ok(overrides)
    }
}

fn theory_source<'a>(root: impl Iterator<Item = &'a Source>, name: &str) -> Result<&'a Source> {
    let found = root
        .filter(|source| source.relative_path == name || source.logical == name)
        .collect::<Vec<_>>();
    match found.as_slice() {
        [] => bail!("build.theory_tactic_timeouts references unknown source: {name}"),
        _ if found.iter().any(|source| source.kind != Kind::TheoryScript) => {
            bail!("build.theory_tactic_timeouts references a non-theory source: {name}");
        }
        [source] => Ok(*source),
        _ => bail!("build.theory_tactic_timeouts references an ambiguous source: {name}"),
    }
}

fn minimum(left: Option<f64>, right: Option<f64>) -> Option<f64> {
    match (left, right) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}

fn timeout(seconds: f64) -> Result<Option<f64>> {
    if !seconds.is_finite() || seconds < 0.0 {
        bail!("tactic_timeout must be finite and non-negative");
    }
    Ok((seconds > 0.0).then_some(seconds))
}

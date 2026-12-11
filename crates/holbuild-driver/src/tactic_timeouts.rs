use std::collections::BTreeMap;

use anyhow::{Result, bail};

use crate::plan::Plan;
use crate::project::Project;
use crate::sources::{Kind, Source};

pub(crate) struct ManifestTimeouts {
    default: f64,
    per_source: BTreeMap<String, f64>,
}

impl ManifestTimeouts {
    pub(crate) fn read(
        project: &Project,
        sources: &[Source],
        entries: Option<&Plan<'_>>,
    ) -> Result<Self> {
        let overrides = project.theory_tactic_timeouts();
        let mut per_source = BTreeMap::new();
        for (name, &timeout) in overrides {
            let matching: Vec<_> = sources
                .iter()
                .filter(|source| {
                    source.package.name == project.name
                        && (source.logical == *name || source.relative_path == *name)
                })
                .collect();
            let source = match matching.as_slice() {
                [] => bail!("build.theory_tactic_timeouts references unknown source: {name}"),
                [source] if source.kind == Kind::TheoryScript => source,
                sources
                    if sources
                        .iter()
                        .all(|source| source.kind == Kind::TheoryScript) =>
                {
                    bail!("build.theory_tactic_timeouts references an ambiguous source: {name}")
                }
                _ => bail!("build.theory_tactic_timeouts references a non-theory source: {name}"),
            };
            if per_source.insert(source.key(), timeout).is_some() {
                bail!(
                    "build.theory_tactic_timeouts references {} more than once",
                    source.logical
                );
            }
        }
        let default = project.tactic_timeout().unwrap_or(2.5);
        let mut entry_limits = BTreeMap::new();
        if let Some(plan) = entries {
            for root in &plan.nodes {
                let source = root.source;
                if source.package.name != project.name {
                    continue;
                }
                let Some(timeout) = project.root_tactic_timeouts().get(&source.relative_path)
                else {
                    continue;
                };
                let deps = plan.dependency_order(root);
                let mut lower = |source: &Source| {
                    if source.package.name == project.name {
                        let value = entry_limits.entry(source.key()).or_insert(default);
                        *value = minimum_positive(*value, timeout.unwrap_or_default());
                    }
                };
                lower(source);
                for index in deps {
                    lower(plan.nodes[index].source);
                }
            }
        }
        entry_limits.extend(per_source);
        Ok(Self {
            default,
            per_source: entry_limits,
        })
    }

    pub(crate) fn for_source(&self, source: &Source) -> f64 {
        self.per_source
            .get(&source.key())
            .copied()
            .unwrap_or(self.default)
    }
}

fn minimum_positive(a: f64, b: f64) -> f64 {
    match (a > 0.0, b > 0.0) {
        (true, true) => a.min(b),
        (true, false) => a,
        _ => b,
    }
}

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::PathBuf;

use anyhow::{Context, Result};

use super::{Selector, data::TheoryData};
use crate::plan::{Load, Plan};
use crate::project::Project;
use crate::sources::Kind;

const KERNEL_BYPASSES: &[&str] = &[
    "disk_thm",
    "Tag.read_disk_tag",
    "mk_axiom_thm",
    "register_replayed_axiom",
    "upd_binding",
    "incorporate_types",
    "incorporate_consts",
    "link_parents",
    "TheoryReader",
    "RunCall",
    "unsafeCast",
    "PolyML.compiler",
    "PolyML.Compiler",
    "PolyML.use",
    "OS.Process.system",
    "Unix.execute",
];

pub(super) fn check(
    project: &Project,
    plan: &Plan<'_>,
    selectors: &[Selector<'_>],
) -> Result<Report> {
    let mut audit = Audit {
        paths: plan
            .nodes
            .iter()
            .map(|node| node.source)
            .filter(|source| source.kind == Kind::TheoryScript)
            .map(|source| {
                let name = bare_theory(&source.logical);
                (
                    name,
                    source
                        .package
                        .obj_dir
                        .join(source.relative_dir())
                        .join(format!("{}.dat", source.logical)),
                )
            })
            .collect(),
        data: BTreeMap::new(),
        bypass: BTreeMap::new(),
    };
    let mut report = Report {
        lines: Vec::new(),
        passed: true,
    };
    for selector in selectors {
        audit.report(project, plan, selector, &mut report)?;
    }
    Ok(report)
}

pub(super) struct Report {
    lines: Vec<String>,
    passed: bool,
}

impl Report {
    pub(super) fn print(self) -> bool {
        for line in self.lines {
            println!("{line}");
        }
        self.passed
    }
}

struct Audit<'a> {
    paths: BTreeMap<&'a str, PathBuf>,
    data: BTreeMap<String, TheoryData>,
    bypass: BTreeMap<usize, Vec<String>>,
}

impl Audit<'_> {
    fn data(&mut self, theory: &str) -> Result<&TheoryData> {
        if !self.data.contains_key(theory) {
            let path = self
                .paths
                .get(theory)
                .with_context(|| format!("theory data not found: {theory}Theory"))?;
            self.data
                .insert(theory.to_owned(), TheoryData::read(path, theory)?);
        }
        Ok(&self.data[theory])
    }

    fn report(
        &mut self,
        project: &Project,
        plan: &Plan<'_>,
        selector: &Selector<'_>,
        report: &mut Report,
    ) -> Result<()> {
        let index = plan
            .nodes
            .iter()
            .position(|node| node.source.logical == selector.theory)
            .context("checked theory is missing from plan")?;
        let mut findings = self.bypass_findings(project, plan, index)?;
        let theory = bare_theory(selector.theory);
        let data = self.data(theory)?;
        let mut checked: Vec<_> = data.theorems.iter().collect();
        if let Some(name) = selector.theorem {
            checked.retain(|(found, _)| found.as_str() == name);
            anyhow::ensure!(
                !checked.is_empty(),
                "theorem not found: {}.{name}",
                selector.theory
            );
        }
        findings.extend(
            checked
                .iter()
                .filter(|(_, theorem)| !theorem.oracles.is_empty())
                .map(|(name, theorem)| {
                    let oracles = theorem
                        .oracles
                        .iter()
                        .cloned()
                        .collect::<Vec<_>>()
                        .join(", ");
                    format!("{}.{name}: {oracles}", selector.theory)
                }),
        );
        findings.extend(
            checked
                .iter()
                .filter(|(_, theorem)| theorem.hypotheses)
                .map(|(name, _)| format!("{}.{name}: undischarged hypotheses", selector.theory)),
        );
        let count = checked.len();
        let parents = data.parents.clone();
        let mut ancestry = Vec::new();
        self.ancestors(&parents, &mut BTreeSet::new(), &mut ancestry)?;
        self.axioms(theory, &mut findings)?;
        for ancestor in ancestry.iter().rev() {
            self.axioms(ancestor, &mut findings)?;
        }
        let subject = selector.theorem.map_or_else(
            || selector.theory.to_owned(),
            |name| format!("{}.{name}", selector.theory),
        );
        let summary = if findings.is_empty() {
            format!("{subject}: clean ({})", counted(count, "theorem"))
        } else {
            report.passed = false;
            format!("{subject}: {}", counted(findings.len(), "finding"))
        };
        report.lines.extend(findings);
        report.lines.push(summary);
        Ok(())
    }

    fn ancestors(
        &mut self,
        parents: &[String],
        seen: &mut BTreeSet<String>,
        names: &mut Vec<String>,
    ) -> Result<()> {
        for parent in parents {
            if self.paths.contains_key(parent.as_str()) && seen.insert(parent.clone()) {
                names.push(parent.clone());
                let parents = self.data(parent)?.parents.clone();
                self.ancestors(&parents, seen, names)?;
            }
        }
        Ok(())
    }

    fn axioms(&mut self, theory: &str, findings: &mut Vec<String>) -> Result<()> {
        findings.extend(
            self.data(theory)?
                .theorems
                .iter()
                .filter(|(_, theorem)| theorem.axiom)
                .map(|(name, _)| format!("{theory}Theory.{name}: axiom")),
        );
        Ok(())
    }

    fn bypass_findings(
        &mut self,
        project: &Project,
        plan: &Plan<'_>,
        index: usize,
    ) -> Result<Vec<String>> {
        let mut closure = BTreeSet::new();
        selected_closure(plan, index, &mut closure);
        let mut findings = Vec::new();
        for index in closure {
            let source = plan.nodes[index].source;
            if source.package.root == project.root || source.package.name != "hol" {
                let cached = match self.bypass.entry(index) {
                    std::collections::btree_map::Entry::Occupied(entry) => entry.into_mut(),
                    std::collections::btree_map::Entry::Vacant(entry) => {
                        let text = fs::read_to_string(&source.path)?;
                        entry.insert(
                            crate::source_directives::code_occurrences(&text, KERNEL_BYPASSES)
                                .into_iter()
                                .map(|(line, name)| {
                                    format!("{}:{line}: kernel bypass: {name}", source.label())
                                })
                                .collect(),
                        )
                    }
                };
                findings.extend(cached.iter().cloned());
            }
        }
        Ok(findings)
    }
}

fn selected_closure(plan: &Plan<'_>, index: usize, seen: &mut BTreeSet<usize>) {
    if seen.insert(index) {
        for load in &plan.nodes[index].loads {
            if let Load::Node(index) = load {
                selected_closure(plan, *index, seen);
            }
        }
    }
}

fn counted(count: usize, noun: &str) -> String {
    format!("{count} {noun}{}", if count == 1 { "" } else { "s" })
}

pub(super) fn bare_theory(name: &str) -> &str {
    name.strip_suffix("Theory").unwrap_or(name)
}

use std::fmt::Write as _;
use std::io::{self, Write as _};
use std::num::NonZeroUsize;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::cli::Invocation;
use crate::project::Project;
use crate::project_inputs::ProjectInputs;
use crate::sources::{Kind, Source};
use crate::targets::did_you_mean;
use crate::toolchain::Toolchain;

pub(crate) fn run(invocation: &Invocation) -> Result<()> {
    let [raw] = invocation.targets.as_slice() else {
        bail!("usage: holbuild execution-plan THEORY:[theorem:|termination:]NAME");
    };
    let selector = Selector::parse(raw)?;
    let inputs = ProjectInputs::discover(invocation.source_dir.as_deref())?;
    let sources = inputs.sources()?;
    let source = selector.source(&sources)?;
    let project = Project::discover(invocation.source_dir.clone())?;
    let cache = invocation.cache_root()?;
    let toolchain = Toolchain::cached(&project.hol, &cache)?;
    let analysis = Analysis::new(
        &toolchain,
        &cache,
        invocation.jobs.map_or(1, NonZeroUsize::get),
    );
    let file = source.path.to_string_lossy();
    let mut file_record: Vec<&str> = vec!["file", "1", &file];
    file_record.extend_from_slice(selector.wants());
    let records = analysis.inspect("analyse", &file_record)?;
    let unit = selector.unit(raw, source, &records)?;
    let plan = analysis.inspect(
        "proof-ir-plan",
        &["theorem", "0", unit.name, unit.start, unit.end, unit.tactic],
    )?;
    let (count, body) = render(&plan)?;
    let kind = if unit.kind == "termination" {
        "termination "
    } else {
        ""
    };
    write!(
        io::stdout().lock(),
        "holbuild proof-ir plan {kind}{theory}:{name} source={path} ({count} steps)\n{body}",
        theory = selector.theory,
        name = unit.name,
        path = source.relative_path,
    )?;
    Ok(())
}

struct Selector<'a> {
    theory: &'a str,
    name: &'a str,
    kind: Option<&'a str>,
}

impl<'a> Selector<'a> {
    fn parse(raw: &'a str) -> Result<Self> {
        let fields = raw.split(':').collect::<Vec<_>>();
        let (theory, kind, name) = match fields.as_slice() {
            [theory, name] => (*theory, None, *name),
            [theory, kind @ ("theorem" | "termination"), name] => (*theory, Some(*kind), *name),
            _ => ("", None, ""),
        };
        if theory.is_empty() || name.is_empty() {
            bail!(
                "invalid execution-plan selector: {raw}; expected THEORY:NAME, THEORY:theorem:NAME or THEORY:termination:NAME"
            );
        }
        Ok(Self { theory, name, kind })
    }

    fn wants(&self) -> &'static [&'static str] {
        match self.kind {
            Some("termination") => &["terminations-strict"],
            Some("theorem") => &["boundaries"],
            _ => &["boundaries", "terminations-strict"],
        }
    }

    fn source<'s>(&self, sources: &'s [Source]) -> Result<&'s Source> {
        let theories = sources
            .iter()
            .filter(|source| source.kind == Kind::TheoryScript);
        let matches = theories
            .clone()
            .filter(|source| source.logical == self.theory)
            .collect::<Vec<_>>();
        match matches.as_slice() {
            [source] => Ok(source),
            [] => bail!(
                "theory not found for execution-plan: {}{}",
                self.theory,
                did_you_mean(self.theory, theories.map(|source| source.logical.as_str())),
            ),
            _ => bail!(
                "ambiguous theory for execution-plan: {} in {}",
                self.theory,
                matches
                    .into_iter()
                    .map(describe)
                    .collect::<Vec<_>>()
                    .join(", "),
            ),
        }
    }

    fn unit<'r>(&self, raw: &str, source: &Source, records: &'r [Vec<String>]) -> Result<Unit<'r>> {
        let units: Vec<_> = records
            .iter()
            .filter_map(|fields| Unit::read(fields))
            .collect();
        for (local, kind) in [
            (false, "theorem"),
            (false, "termination"),
            (true, "theorem"),
            (true, "termination"),
        ] {
            if kind == "termination"
                && let Some(message) = records.iter().find_map(|fields| match fields.as_slice() {
                    [tag, message] if tag == "terminations-error" => Some(message),
                    _ => None,
                })
            {
                bail!("{message}");
            }
            let mut matching = units
                .iter()
                .filter(|unit| unit.local == local && unit.kind == kind && unit.name == self.name);
            let Some(unit) = matching.next() else {
                continue;
            };
            if matching.next().is_some() {
                let label = if kind == "termination" {
                    "termination proof"
                } else {
                    "theorem"
                };
                bail!("duplicate {label} in {}: {}", describe(source), self.name);
            }
            return Ok(*unit);
        }
        bail!(
            "proof unit not found for execution-plan: {raw}{}",
            did_you_mean(self.name, units.iter().map(|unit| unit.name)),
        )
    }
}

fn describe(source: &Source) -> String {
    format!(
        "{}:{} ({})",
        source.package.name, source.relative_path, source.logical
    )
}

#[derive(Clone, Copy)]
struct Unit<'a> {
    kind: &'static str,
    name: &'a str,
    start: &'a str,
    end: &'a str,
    local: bool,
    tactic: &'a str,
}

impl<'a> Unit<'a> {
    fn read(fields: &'a [String]) -> Option<Self> {
        let (kind, name, start, end, local, tactic) = match fields {
            [tag, _, name, _, _, _, _, start, end, _, _, local, tactic] if tag == "boundary" => {
                ("theorem", name, start, end, local, tactic)
            }
            [
                tag,
                name,
                _,
                _,
                _,
                _,
                _,
                _,
                start,
                end,
                _,
                local,
                tactic,
                _,
                _,
            ] if tag == "termination" => ("termination", name, start, end, local, tactic),
            _ => return None,
        };
        Some(Self {
            kind,
            name,
            start,
            end,
            local: local == "true",
            tactic,
        })
    }
}

fn render(records: &[Vec<String>]) -> Result<(usize, String)> {
    let mut branches = Vec::new();
    let mut active = false;
    let mut output = String::new();
    let mut count = 0;
    for fields in records {
        let [tag, kind, rest @ ..] = fields.as_slice() else {
            continue;
        };
        if tag == "begin-proof-ir" {
            active = true;
        }
        if tag == "end-proof-ir" {
            return Ok((count, output));
        }
        if tag != "proof-step" || !active {
            continue;
        }
        let (indent, text) = display(kind, rest, &mut branches)?;
        let _ = writeln!(output, "  {count:02} {}{text}", "  ".repeat(indent));
        count += 1;
    }
    bail!("proof-IR plan missing for execution-plan proof unit")
}

fn display(kind: &str, fields: &[String], branches: &mut Vec<usize>) -> Result<(usize, String)> {
    let indent: usize = branches.iter().sum();
    let label = match (kind, fields) {
        ("end", []) => {
            return Ok((
                indent - branches.pop().unwrap_or_default(),
                "end".to_owned(),
            ));
        }
        ("case" | "alternative", [number]) => return Ok((indent - 1, format!("{kind} {number}"))),
        ("step" | "list-step", [_, _, label, _]) => return Ok((indent, format!("{kind} {label}"))),
        ("each" | "cases" | "repeat" | "try", [_, _]) => kind.to_owned(),
        ("choice", [_, _, label]) => format!("choice {label}"),
        ("select", [_, _, selector @ ..]) => format!("select {}", selector.join(" ")),
        _ => bail!("bad proof-ir step response"),
    };
    branches.push(if matches!(kind, "cases" | "choice") {
        2
    } else {
        1
    });
    Ok((indent, label))
}

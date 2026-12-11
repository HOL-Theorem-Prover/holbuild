use std::fmt::Write as _;
use std::io::{self, Write as _};
use std::num::NonZeroUsize;

use anyhow::{Result, bail};

use crate::Resolved;
use crate::analysis::Analysis;
use crate::cli::Invocation;
use crate::project::Project;
use crate::sources::Source;
use crate::targets::{describe_source, did_you_mean, find_theory};

pub(crate) fn run(invocation: &Invocation) -> Result<()> {
    let [raw] = invocation.targets.as_slice() else {
        bail!("usage: holbuild execution-plan THEORY:[theorem:|termination:]NAME");
    };
    let selector = Selector::parse(raw)?;
    let project = Project::discover(invocation.source_dir.clone())?;
    let cache = invocation.cache_root()?;
    let Resolved {
        graph, toolchain, ..
    } = Resolved::new(invocation, &project, &cache)?;
    let sources = graph.sources(&toolchain)?;
    let source = &sources[find_theory("execution-plan", &sources, selector.theory)?];
    let analysis = Analysis::new(
        &toolchain,
        &cache,
        invocation.jobs.map_or(1, NonZeroUsize::get),
    );
    let file = source.path.to_string_lossy();
    let scan = |want| analysis.inspect("analyse", &["file", "1", &file, want], &source.path);
    let mut records = scan(if selector.kind == Some("termination") {
        "terminations-strict"
    } else {
        "boundaries"
    })?;
    if selector.kind.is_none()
        && !records
            .iter()
            .filter_map(|fields| Unit::read(fields))
            .any(|unit| !unit.local && unit.name == selector.name)
    {
        records.extend(scan("terminations-strict")?);
    }
    let unit = selector.unit(raw, source, &records)?;
    let plan = analysis.inspect(
        "proof-ir-plan",
        &["theorem", "0", unit.name, unit.start, unit.end, unit.tactic],
        &source.path,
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
                bail!(
                    "duplicate {label} in {}: {}",
                    describe_source(source),
                    self.name
                );
            }
            return Ok(*unit);
        }
        bail!(
            "proof unit not found for execution-plan: {raw}{}",
            did_you_mean(self.name, units.iter().map(|unit| unit.name)),
        )
    }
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

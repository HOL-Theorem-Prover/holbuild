mod audit;
mod data;
mod fingerprint;

use anyhow::{Result, bail};
use std::collections::BTreeSet;
use std::fmt;

use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::project_inputs::ProjectInputs;
use crate::targets::did_you_mean;

pub(crate) fn run(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    let args = &invocation.options;
    let fingerprint = args.get_flag("fingerprint");
    if invocation.targets.is_empty() {
        if fingerprint {
            bail!("check --fingerprint requires at least one theory");
        }
        if args.get_flag("with-fingerprints") {
            bail!("check --with-fingerprints requires at least one selector");
        }
        bail!(
            "usage: holbuild check THEORY[:THEOREM] [THEORY[:THEOREM] ...] | check --fingerprint THEORY [THEORY ...]"
        );
    }
    let inputs = ProjectInputs::discover(invocation.source_dir.as_deref())?;
    let names = inputs.names("check");
    let selectors = invocation
        .targets
        .iter()
        .map(|raw| Selector::parse(raw, fingerprint, &names))
        .collect::<Result<Vec<_>>>()?;
    let mut seen = BTreeSet::new();
    let targets = selectors
        .iter()
        .filter(|selector| seen.insert(selector.theory))
        .map(|selector| selector.theory.to_owned())
        .collect::<Vec<_>>();
    if args.get_one::<String>("remote-exec").is_some() {
        bail!("holbuild check --remote-exec: not supported by this build yet");
    }
    if args.get_flag("remote-only") {
        bail!("--remote-only needs --remote-exec URL");
    }
    crate::build_and_inspect(invocation, &targets, summary, |project, plan, toolchain| {
        let passed = fingerprint || audit::check(project, plan, &selectors)?;
        if fingerprint || args.get_flag("with-fingerprints") {
            fingerprint::run(invocation, project, toolchain, &selectors)?;
        }
        if !passed {
            bail!(CheckFailed);
        }
        Ok(())
    })
}

#[derive(Debug)]
pub(crate) struct CheckFailed;

impl fmt::Display for CheckFailed {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("check found problems")
    }
}

impl std::error::Error for CheckFailed {}

struct Selector<'a> {
    theory: &'a str,
    theorem: Option<&'a str>,
}

impl<'a> Selector<'a> {
    fn parse(text: &'a str, fingerprint: bool, names: &[String]) -> Result<Self> {
        let (theory, theorem) = match text.split_once(':') {
            Some((theory, theorem))
                if !theory.is_empty() && !theorem.is_empty() && !theorem.contains(':') =>
            {
                if fingerprint {
                    bail!("check --fingerprint takes a theory, not THEORY:THEOREM");
                }
                (theory, Some(theorem))
            }
            None if !text.is_empty() => (text, None),
            _ => bail!("check requires THEORY or THEORY:THEOREM"),
        };
        if !names.iter().any(|name| name == theory) {
            bail!(
                "theory not found for check: {theory}{}",
                did_you_mean(theory, names.iter().map(String::as_str))
            );
        }
        Ok(Self { theory, theorem })
    }
}

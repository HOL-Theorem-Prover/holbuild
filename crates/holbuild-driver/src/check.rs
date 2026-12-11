mod audit;
mod data;
mod fingerprint;

use anyhow::{Result, bail};
use std::collections::BTreeSet;
use std::fmt;

use crate::RequestedTargets;
use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::project::Project;
use crate::project_inputs::ProjectInputs;
use crate::toolchain::Toolchain;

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
    let selectors = invocation
        .targets
        .iter()
        .map(|raw| Selector::parse(raw, fingerprint))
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
    let run_loads = &inputs.run().loads;
    let mut pending = None;
    crate::build_and_inspect(
        invocation,
        RequestedTargets::Check(&targets),
        summary,
        |project, plan, toolchain| {
            let inspect = Inspection {
                theories: &targets,
                report: (!fingerprint)
                    .then(|| audit::check(project, plan, &selectors))
                    .transpose(),
                fingerprints: (fingerprint || args.get_flag("with-fingerprints"))
                    .then(|| fingerprint::Session::new(project, toolchain, plan))
                    .transpose()?,
            };
            if run_loads.is_empty() {
                inspect.finish(invocation, project, toolchain)
            } else {
                pending = Some(inspect);
                Ok(())
            }
        },
    )?;
    if let Some(mut inspect) = pending {
        crate::build_and_inspect(
            invocation,
            RequestedTargets::Build(run_loads),
            summary,
            |project, plan, toolchain| {
                let _stage = inspect
                    .fingerprints
                    .as_mut()
                    .map(|session| {
                        fingerprint::stage_run_loads(project, plan, run_loads, &mut session.loads)
                    })
                    .transpose()?;
                inspect.finish(invocation, project, toolchain)
            },
        )?;
    }
    Ok(())
}

struct Inspection<'a> {
    theories: &'a [String],
    report: Result<Option<audit::Report>>,
    fingerprints: Option<fingerprint::Session>,
}

impl Inspection<'_> {
    fn finish(self, invocation: &Invocation, project: &Project, tc: &Toolchain) -> Result<()> {
        let passed = self.report?.is_none_or(audit::Report::print);
        if let Some(session) = self.fingerprints {
            fingerprint::run(invocation, project, tc, self.theories, &session)?;
        }
        if !passed {
            bail!(CheckFailed);
        }
        Ok(())
    }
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
    fn parse(text: &'a str, fingerprint: bool) -> Result<Self> {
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
        Ok(Self { theory, theorem })
    }
}

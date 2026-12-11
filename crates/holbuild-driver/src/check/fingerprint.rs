use std::collections::BTreeSet;
use std::io::Write as _;

use anyhow::{Result, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use super::{Selector, audit::bare_theory};
use crate::cli::Invocation;
use crate::project::Project;
use crate::session::{context_file, hol_args, sml_string};
use crate::toolchain::Toolchain;

pub(super) fn run(
    invocation: &Invocation,
    project: &Project,
    tc: &Toolchain,
    selectors: &[Selector<'_>],
) -> Result<()> {
    let mut seen = BTreeSet::new();
    let loads: Vec<_> = selectors
        .iter()
        .filter(|selector| seen.insert(selector.theory))
        .map(|selector| selector.theory.to_owned())
        .collect();
    let context = context_file(project, &loads, false, None)?;
    let dir = project.holbuild_dir();
    let mut script = tempfile::Builder::new()
        .prefix("holbuild-check-")
        .suffix(".sml")
        .tempfile_in(&dir)?;
    let runtime = crate::runtime::root();
    for file in ["spawn", "temp_path", "hash"] {
        writeln!(
            script,
            "use {};",
            sml_string(&runtime.join(format!("sml/{file}.sml")).to_string_lossy())
        )?;
    }
    let names = loads
        .iter()
        .map(|name| sml_string(bare_theory(name)))
        .collect::<Vec<_>>();
    writeln!(script, "local\n  val theories = [{}]", names.join(", "))?;
    write!(script, "{}", include_str!("fingerprint.sml"))?;
    script.flush()?;
    let mut args = hol_args(invocation, "run");
    args.extend([
        "--holstate".into(),
        tc.holdir.join("bin/hol.state").into(),
        context.path().into(),
        script.path().into(),
    ]);
    let lease = crate::session::reserve(invocation)?;
    let result = Supervised::spawn_with_reservation(
        &ChildSpec {
            program: tc.holdir.join("bin/hol").into(),
            args,
            env: Vec::new(),
            dir: project.root.clone(),
            output: ChildOutput::Inherit,
            oom_score: None,
            mutation_lease: None,
        },
        lease.as_ref(),
    )?
    .wait()?;
    if result.code != 0 {
        bail!(super::CheckFailed);
    }
    Ok(())
}

use std::io::Write as _;
use std::path::Path;

use anyhow::{Context, Result, bail};
use holbuild_core::{ChildOutput, ChildSpec};

use super::audit::bare_theory;
use crate::cli::Invocation;
use crate::files::copy_atomic;
use crate::outputs::{hol_objs_copy, load_stem};
use crate::plan::Plan;
use crate::project::Project;
use crate::session::{Start, context_file, hol_args, sml_string};
use crate::sources::Kind;
use crate::toolchain::Toolchain;

pub(super) struct Session {
    start: Start,
    pub(super) loads: Vec<String>,
}

impl Session {
    pub(super) fn new(project: &Project, tc: &Toolchain, plan: &Plan<'_>) -> Result<Self> {
        let start = Start::for_check(project, tc, plan)?;
        let loads = plan
            .nodes
            .iter()
            .filter(|node| node.target)
            .map(|node| load_stem(node.source).display().to_string())
            .collect();
        Ok(Self { start, loads })
    }
}

pub(super) fn stage_run_loads(
    project: &Project,
    plan: &Plan<'_>,
    names: &[String],
    loads: &mut Vec<String>,
) -> Result<tempfile::TempDir> {
    let stage = tempfile::Builder::new()
        .prefix("check-loads-")
        .tempdir_in(project.holbuild_dir())?;
    for name in names {
        loads.push(run_load_stem(plan, name, stage.path())?);
    }
    Ok(stage)
}

fn run_load_stem(plan: &Plan<'_>, name: &str, stage: &Path) -> Result<String> {
    let sources = || {
        plan.nodes
            .iter()
            .map(|node| node.source)
            .filter(|source| source.logical == name)
    };
    let implementation = sources()
        .find(|source| source.kind != Kind::Sig)
        .map(load_stem)
        .with_context(|| format!("run load has no theory or structure: {name}"))?;
    let Some(interface) = sources()
        .find(|source| source.kind == Kind::Sig)
        .map(load_stem)
        .filter(|stem| stem != &implementation)
    else {
        return Ok(implementation.display().to_string());
    };
    // HOL opens the two manifests at the same stem.
    let stem = stage.join(name);
    for (from, ext) in [(interface, "ui"), (implementation, "uo")] {
        let to = stem.with_added_extension(ext);
        let manifest = from.with_added_extension(ext);
        copy_atomic(&manifest, &to)?;
        copy_atomic(&manifest, &hol_objs_copy(&to))?;
    }
    Ok(stem.display().to_string())
}

pub(super) fn run(
    invocation: &Invocation,
    project: &Project,
    tc: &Toolchain,
    theories: &[String],
    session: &Session,
) -> Result<()> {
    let context = context_file(project, &session.loads, session.start.checkpoint, None)?;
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
    let names = theories
        .iter()
        .map(|name| sml_string(bare_theory(name)))
        .collect::<Vec<_>>();
    writeln!(script, "local\n  val theories = [{}]", names.join(", "))?;
    write!(script, "{}", include_str!("fingerprint.sml"))?;
    script.flush()?;
    let mut args = hol_args(invocation, "run");
    args.extend([
        "--holstate".into(),
        session.start.state.as_os_str().into(),
        context.path().into(),
        script.path().into(),
    ]);
    let lease = crate::session::reserve(invocation)?;
    let result = crate::timing::run(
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
    )?;
    if result.code != 0 {
        bail!(super::CheckFailed);
    }
    Ok(())
}

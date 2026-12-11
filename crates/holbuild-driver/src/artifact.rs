use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use anyhow::{Context, Result, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::lock::ProjectLock;
use crate::plan::{Load, Plan};
use crate::project::Project;
use crate::project_inputs::ProjectInputs;
use crate::sources::{Kind, Source};
use crate::targets::did_you_mean;
use crate::toolchain::Toolchain;

pub(crate) fn buildhol(invocation: &Invocation) -> Result<()> {
    let project = Project::discover(invocation.source_dir.clone())?;
    if invocation.options.get_flag("trknl") {
        bail!("holbuild buildhol --trknl: not supported by this build yet");
    }
    let toolchain = Toolchain::cached(&project.hol, &invocation.cache_root()?)?;
    println!("{}", toolchain.holdir.display());
    Ok(())
}

pub(crate) fn run(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    if invocation.command == "clean" {
        return clean(invocation);
    }
    let command = invocation.command.as_str();
    let [name] = invocation.targets.as_slice() else {
        bail!("usage: holbuild {command} NAME");
    };
    let inputs = ProjectInputs::discover(invocation.source_dir.as_deref())?;
    let other = if command == "heap" {
        "executable"
    } else {
        "heap"
    };
    let image = match inputs.image(command, name) {
        Some(image) => image,
        None if inputs.image(other, name).is_some() => {
            bail!("{name} is a {other} target, not a {command} target")
        }
        None => {
            let names = inputs.names(command);
            bail!(
                "unknown {command} target: {name}{}",
                did_you_mean(name, names.iter().map(String::as_str))
            );
        }
    };
    if image.objects.is_empty() {
        bail!("{command} target has no objects: {name}");
    }
    if invocation
        .options
        .get_one::<String>("remote-exec")
        .is_some()
    {
        bail!("holbuild {command} --remote-exec: not supported by this build yet");
    }
    if invocation.options.get_flag("remote-only") {
        bail!("--remote-only needs --remote-exec URL");
    }
    crate::build_and_inspect(invocation, &image.objects, summary, |project, plan| {
        let toolchain = Toolchain::cached(&project.hol, &invocation.cache_root()?)?;
        export(invocation, project, &toolchain, image, plan)
    })
}

fn export(
    invocation: &Invocation,
    project: &Project,
    toolchain: &Toolchain,
    image: &crate::project_inputs::Image,
    plan: &Plan<'_>,
) -> Result<()> {
    let dir = project.holbuild_dir();
    let stage = dir.join("stage/heap");
    fs::create_dir_all(&stage)?;
    let log = stage.join("holbuild-heap.log");
    let output = project.root.join(&image.output);
    if let Some(parent) = output.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut args = crate::session::hol_args(invocation, "buildheap");
    args.extend([
        "--noconfig".into(),
        "--holstate".into(),
        toolchain.holdir.join("bin/hol.state").into(),
        "-F".into(),
    ]);
    if invocation.command == "executable" {
        args.push(format!("--exe={}", image.main.as_deref().unwrap_or("main")).into());
    }
    args.extend(["-o".into(), output.clone().into()]);
    args.extend(image_arguments(plan, &invocation.command)?);
    let status = Supervised::spawn(&ChildSpec {
        program: toolchain.holdir.join("bin/hol").into(),
        args,
        env: Vec::new(),
        dir: project.root.clone(),
        output: ChildOutput::File(log.clone()),
        oom_score: None,
        mutation_lease: None,
    })?
    .wait()?;
    if status.code != 0 {
        bail!(
            "hol buildheap failed while exporting heap: {}\n{}",
            output.display(),
            fs::read_to_string(log)?
        );
    }
    fs::remove_dir_all(stage)?;
    Ok(())
}

fn image_arguments(plan: &Plan<'_>, command: &str) -> Result<Vec<OsString>> {
    let mut args = Vec::new();
    let mut external = BTreeSet::new();
    for node in &plan.nodes {
        for load in &node.loads {
            match load {
                Load::Theory(name) | Load::Library(name) if external.insert(name) => {
                    args.push(name.into());
                }
                _ => (),
            }
        }
    }
    for node in &plan.nodes {
        let source = node.source;
        let stem = match source.kind {
            Kind::TheoryScript => source
                .package
                .obj_dir
                .join(source.relative_dir())
                .join(&source.logical),
            Kind::Sml => source.package.obj_dir.join(source.relative_stem()),
            Kind::Sig if command == "executable" => source.path.clone(),
            Kind::Sig => bail!(
                "heap objects cannot be signature targets: {}",
                source.logical
            ),
        };
        args.push(stem.into());
    }
    Ok(args)
}

fn clean(invocation: &Invocation) -> Result<()> {
    let inputs = ProjectInputs::discover(invocation.source_dir.as_deref())?;
    if invocation.targets.is_empty() {
        bail!("usage: holbuild clean THEORY...");
    }
    let directory =
        if invocation.source_dir.is_some() || std::env::var_os("HOLBUILD_SOURCE_DIR").is_some() {
            std::env::current_dir()?.join(".holbuild")
        } else {
            inputs.root.join(".holbuild")
        };
    let _lock = ProjectLock::acquire(&directory, "clean")?;
    let sources = inputs.sources()?;
    let selection = invocation
        .targets
        .iter()
        .map(|target| clean_target(&sources, target))
        .collect::<Result<Vec<_>>>()?;
    for source in selection {
        clean_outputs(&directory, source)?;
        println!("cleaned {}", source.logical);
    }
    println!(
        "note: subsequent builds may restore cleaned targets from the global cache; use `holbuild build --no-cache TARGET...` to force a local rebuild"
    );
    Ok(())
}

fn clean_target<'a>(sources: &'a [Source], target: &str) -> Result<&'a Source> {
    if [".uo", ".ui", ".dat", ".art"]
        .iter()
        .any(|suffix| target.ends_with(suffix))
    {
        bail!("build targets are logical names, not object files: {target}");
    }
    let path = Path::new(target).canonicalize().ok();
    let source = sources
        .iter()
        .find(|source| {
            source.logical == target
                || path
                    .as_ref()
                    .is_some_and(|path| source.path.canonicalize().is_ok_and(|file| file == *path))
        })
        .with_context(|| format!("unknown clean target: {target}"))?;
    if source.kind != Kind::TheoryScript {
        bail!("clean only supports theory targets: {}", source.logical);
    }
    Ok(source)
}

fn clean_outputs(directory: &Path, source: &Source) -> Result<()> {
    let objects = directory.join("obj").join(source.relative_dir());
    let name = &source.logical;
    for ext in ["uo", "ui", "sml", "sig", "dat", "art"] {
        let file = format!("{name}.{ext}");
        remove(&objects.join(&file))?;
        remove(&objects.join(".hol/objs").join(file))?;
    }
    remove(&objects.join(format!(
            "{}.uo",
            source
                .path
                .file_stem()
                .unwrap_or_default()
                .to_string_lossy()
        )))?;
    remove(&objects.join(format!("{name}.uo.deps")))?;
    remove(&objects.join(format!("{name}.tr.gz")))?;
    let records = directory.join("dep").join(&source.package.name);
    remove(&records.join(format!("{}.key", source.relative_path)))?;
    remove(&records.join(format!("{}.deps", source.relative_path)))?;
    Ok(())
}

fn remove(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

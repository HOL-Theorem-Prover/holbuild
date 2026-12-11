use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::Path;

use anyhow::{Result, bail};
use holbuild_core::{ChildOutput, ChildSpec, SpecDirective, SpecLoad, Supervised};

use crate::files::write_atomic;
use crate::prelude::sml_path;
use crate::status::Mode;
use crate::toolchain::{Toolchain, hol_run_args};

use super::super::Options;
use super::super::inputs::WorkerFiles;

pub(super) fn skipped<'a>(
    directives: impl Iterator<Item = &'a SpecDirective>,
    inputs: &WorkerFiles<'_>,
    toolchain: &Toolchain,
    options: &Options,
    environment: &[(std::ffi::OsString, std::ffi::OsString)],
) -> Vec<(SpecLoad, &'a str)> {
    let base = base_loaded(inputs, toolchain, options, environment).unwrap_or_else(|error| {
        eprintln!("holbuild: warning: keeping every base preload: {error:#}");
        String::new()
    });
    let mut loaded: BTreeSet<_> = base.lines().map(str::to_owned).collect();
    directives
        .filter_map(|line| match line {
            SpecDirective::Load(kind, name) => Some((*kind, name.as_str())),
            _ => None,
        })
        .filter_map(|(kind, name)| {
            let path = Path::new(name);
            let name_part = path.file_name()?.to_str()?;
            if loaded.contains(name_part) {
                return Some(Ok((kind, name)));
            }
            if kind == SpecLoad::Object
                && let Err(error) = record_loaded(&inputs.root.join(path), &mut loaded)
            {
                return Some(Err(error));
            }
            None
        })
        .collect::<io::Result<_>>()
        .unwrap_or_default()
}

fn record_loaded(path: &Path, loaded: &mut BTreeSet<String>) -> io::Result<()> {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return Ok(());
    };
    if !path.is_absolute()
        || path
            .extension()
            .is_some_and(|ext| ext == "sig" || ext == "sml")
    {
        return Ok(());
    }
    if loaded.insert(name.to_owned()) {
        for suffix in ["ui", "uo"] {
            let lines = fs::read_to_string(path.with_added_extension(suffix))?;
            for dependency in lines.lines().filter(|line| !line.is_empty()) {
                record_loaded(Path::new(dependency), loaded)?;
            }
        }
    }
    Ok(())
}

fn base_loaded(
    inputs: &WorkerFiles<'_>,
    toolchain: &Toolchain,
    options: &Options,
    environment: &[(std::ffi::OsString, std::ffi::OsString)],
) -> Result<String> {
    let path = inputs
        .local
        .root
        .join("toolchain-base-loaded")
        .join(toolchain.exact_key()?);
    if let Ok(loaded) = fs::read_to_string(&path) {
        return Ok(loaded);
    }
    let dir = tempfile::tempdir_in(inputs.root)?;
    let listing = dir.path().join("loaded");
    let script = dir.path().join("probe.sml");
    let destination = sml_path(&listing);
    write_atomic(
        &script,
        &format!(
            "val _ = let val out = TextIO.openOut {destination} in \
         List.app (fn m => TextIO.output (out, m ^ \"\\n\")) (Meta.loaded ()); TextIO.closeOut out end;\n"
        ),
    )?;
    let mut args = hol_run_args(&toolchain.holdir.join("bin/hol.state"), options.max_heap);
    args.push(script.into_os_string());
    let spec = ChildSpec {
        program: toolchain.holdir.join("bin/hol").into_os_string(),
        args,
        env: environment.to_vec(),
        dir: dir.path().to_owned(),
        output: ChildOutput::Capture,
        oom_score: Some(200),
        mutation_lease: None,
    };
    let reservation = options
        .cooperation
        .as_ref()
        .map(|cooperation| {
            cooperation.reserve_until(
                || inputs.cancel.stopped(),
                |detail| Mode::Normal.waiting_for_memory(None, detail),
            )
        })
        .transpose()?;
    let (child, _guard) = inputs.cancel.launch(dir.path(), || {
        Supervised::spawn_isolated(&spec, reservation.as_ref())
    })?;
    drop(reservation);
    let status = child.wait()?;
    if status.code != 0 {
        bail!(
            "the toolchain's base state did not run: {}",
            String::from_utf8_lossy(&status.output)
        );
    }
    let loaded = fs::read_to_string(listing)?;
    if loaded.is_empty() {
        bail!("the toolchain's base state reported no loaded modules");
    }
    write_atomic(&path, &loaded)?;
    Ok(loaded)
}

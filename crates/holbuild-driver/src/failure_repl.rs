use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::Result;

use crate::deps_checkpoint::DepsCheckpoint;
use crate::execution_options::ExecutionOptions;
use crate::files::write_atomic;
use crate::prelude::{sml_path, sml_string};
use crate::proof_checkpoints::remove_checkpoint;
use crate::toolchain::Toolchain;

pub(crate) fn termination_heap(marker: &Path) -> PathBuf {
    marker.with_file_name("holbuild-termination-repl.save")
}

pub(crate) struct FailedProof<'a> {
    pub(crate) path: &'a Path,
    pub(crate) termination: Option<(&'a str, &'a str)>,
}

pub(crate) fn open(
    tc: &Toolchain,
    options: &ExecutionOptions,
    proof: Option<FailedProof<'_>>,
    deps: &DepsCheckpoint,
    stage: &Path,
    loaded: Option<&Path>,
) -> Result<()> {
    let termination = stage.join("holbuild-termination-repl.save");
    let checkpoint = if let Some(proof) = &proof {
        Some(("failed-prefix", proof.path))
    } else if let Some(path) = loaded.filter(|path| {
        *path != deps.path
            && path
                .parent()
                .and_then(Path::file_name)
                .is_none_or(|name| name != ".failed")
            && path.is_file()
    }) {
        Some(("checkpoint", path))
    } else {
        deps.marked()
            .then_some(("deps-loaded", deps.path.as_path()))
    };
    let Some((kind, path)) = checkpoint else {
        eprintln!("holbuild: --repl-on-failure requested, but no valid checkpoint is available");
        return Ok(());
    };

    let bootstrap = stage.join("holbuild-failure-repl.sml");
    let text = proof.map_or_else(
        || "val _ = HolbuildRuntime.print \"holbuild: loaded checkpoint has no active proof state.\\n\";\n".to_owned(),
        |proof| {
            let bind = proof.termination.map_or_else(
                || "NONE".to_owned(),
                |(name, induction)| format!("(SOME (HolbuildTerminationCheckpointRuntime.bind_repl {} {}))", sml_string(name), sml_string(induction)),
            );
            format!(
                "val _ =\n  (HolbuildProofRuntime.install_repl_proof_state {bind};\n\
                 HolbuildRuntime.print \"holbuild: failed proof state loaded; run p(); or proofManagerLib.p(); to inspect it.\\n\")\n\
                 handle e => HolbuildRuntime.print (\"holbuild: could not install failed proof state in proof manager: \" ^ General.exnMessage e ^ \"\\n\");\n"
            )
        },
    );
    write_atomic(&bootstrap, &text)?;
    eprintln!(
        "holbuild: starting HOL repl from {kind} checkpoint\ncheckpoint: {}",
        path.display()
    );
    let mut command = Command::new(tc.holdir.join("bin/hol"));
    command.arg("--gcthreads=1");
    if let Some(max_heap) = options.max_heap {
        command.arg("--maxheap").arg(max_heap.to_string());
    }
    let status = command
        .args(["repl", "--noconfig", "--holstate"])
        .arg(path)
        .arg(bootstrap)
        .status();
    remove_checkpoint(&termination)?;
    status?;
    Ok(())
}

pub(crate) fn failed_start(log: &str) -> Option<usize> {
    let mut active = None;
    let mut first_failure = None;
    for line in log.lines() {
        if line.starts_with("holbuild termination definition end for ") {
            active = None;
        } else if let Some((_, start)) = line
            .strip_prefix("holbuild termination definition start for ")
            .and_then(|line| line.rsplit_once(" at "))
        {
            active = start.parse().ok();
        } else if first_failure.is_none()
            && let Some(start) = line.strip_prefix("holbuild failed declaration start: ")
        {
            first_failure = start.parse().ok();
        }
    }
    active.or(first_failure)
}

pub(crate) fn is_termination_heap(termination: &Path, start: usize) -> bool {
    termination.is_file()
        && fs::read_to_string(termination.with_added_extension("ok"))
            .is_ok_and(|text| text.trim().parse::<usize>() == Ok(start))
}

pub(crate) fn runtime_path(marker: &Path) -> String {
    format!("SOME {}", sml_path(&termination_heap(marker)))
}

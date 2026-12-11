use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};
use holbuild_core::{ActionEvent, CacheClient, InlineBlob, file_sha256};

use crate::files::{copy_atomic, remove_if_present, write_atomic};
use crate::plan::Node;
use crate::remote::BatchOutcome;
use crate::sources::Kind;
use crate::theory_specs::label;

use super::RemoteBuild;

impl RemoteBuild<'_> {
    pub(super) fn restore_completed_logs(&self, batch: &BatchOutcome) -> Result<()> {
        let requested: Vec<_> = self
            .specs
            .plan
            .nodes
            .iter()
            .enumerate()
            .filter(|(_, node)| node.source.kind == Kind::TheoryScript && self.required_log(node))
            .collect();
        for (_, node) in &requested {
            let path = self.log_path(node);
            remove_if_present(&path)?;
            remove_if_present(&path.with_file_name("proof-trace.log"))?;
        }
        let mut traces = Vec::new();
        for (index, node) in requested {
            let action = batch.action(&self.specs.keys[index]).ok_or_else(|| {
                anyhow!(
                    "remote batch did not execute the required theory {}",
                    label(node.source)
                )
            })?;
            let path = self.fetch_log(action)?.ok_or_else(|| {
                anyhow!(
                    "could not fetch the remote build log for {}",
                    label(node.source)
                )
            })?;
            if self.traced(node) {
                traces.push(path);
            }
        }
        for (index, node) in self.specs.plan.nodes.iter().enumerate() {
            if !self.required_log(node)
                && let Some(action) = batch.action(&self.specs.keys[index])
                && action.log_sha256.is_some()
                && !self.fetch_log(action).is_ok_and(|path| path.is_some())
            {
                eprintln!(
                    "holbuild: warning: could not fetch the remote build log for {}",
                    label(node.source)
                );
            }
        }
        for path in traces {
            let trace = path.with_file_name("proof-trace.log");
            copy_atomic(&path, &trace)?;
            if let Ok(text) = fs::read_to_string(&path) {
                print!("{}", crate::diagnostics::summarize_trace(&text));
            }
            println!("proof step trace log: {}", trace.display());
        }
        Ok(())
    }

    fn traced(&self, node: &Node<'_>) -> bool {
        self.specs.options.tracing.steps && self.specs.options.proof_enabled(node)
    }

    fn required_log(&self, node: &Node<'_>) -> bool {
        self.specs.options.forces(node) || self.traced(node)
    }

    fn log_path(&self, node: &Node<'_>) -> PathBuf {
        self.specs
            .project
            .holbuild_dir()
            .join("logs/current")
            .join(&node.source.package.name)
            .join(&node.source.logical)
            .join("build.log")
    }

    pub(super) fn restore_other_logs(
        &self,
        batch: &BatchOutcome,
        include: impl Fn(&ActionEvent) -> bool,
    ) {
        for action in batch.actions().filter(|action| include(action)) {
            let Some(hash) = &action.log_sha256 else {
                continue;
            };
            if !self.specs.keys.contains(&action.input_key) {
                report_batch_log(self.cache, &self.specs.project.holbuild_dir(), action, hash);
                continue;
            }
            match self.fetch_log(action) {
                Ok(Some(path)) if action.state != holbuild_core::ActionState::Done => {
                    eprintln!("{}", crate::diagnostics::log_tail(&path));
                }
                Err(error) => eprintln!(
                    "holbuild: warning: could not fetch the build log of {}: {error:#}",
                    action.theory
                ),
                Ok(_) => {}
            }
        }
    }

    pub(super) fn fetch_log(&self, action: &ActionEvent) -> Result<Option<PathBuf>> {
        self.fetch_log_on(self.cache, action)
    }

    pub(super) fn fetch_log_on(
        &self,
        cache: &CacheClient,
        action: &ActionEvent,
    ) -> Result<Option<PathBuf>> {
        let Some(hash) = &action.log_sha256 else {
            return Ok(None);
        };
        let Some(node) = self.node_for_key(&action.input_key) else {
            return Ok(None);
        };
        let path = self.log_path(node);
        if file_sha256(&path).is_ok_and(|digest| &digest == hash) {
            return Ok(Some(path));
        }
        fetch(cache, action, hash, &path).map(|found| found.then_some(path))
    }
}

fn fetch(cache: &CacheClient, action: &ActionEvent, hash: &str, path: &Path) -> Result<bool> {
    if let Some(inline) = &action.log_inline
        && let Ok(blob) = InlineBlob::from_hex(hash, inline)
    {
        write_atomic(path, blob.bytes())?;
        return Ok(true);
    }
    Ok(cache.fetch_blob(hash, None, path)?)
}

pub(super) fn report_batch_log(
    cache: &CacheClient,
    holbuild: &Path,
    action: &ActionEvent,
    hash: &str,
) {
    let warn = |reason: &str| {
        eprintln!(
            "holbuild: warning: remote execution: could not fetch the build log of {}: {reason}",
            action.theory
        );
    };
    if hash.len() != 64
        || !hash
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        warn(&format!(
            "the coordinator named a malformed log hash: {hash}"
        ));
        return;
    }
    let path = holbuild.join("logs/remote").join(format!("{hash}.log"));
    match fetch(cache, action, hash, &path) {
        Ok(true) => eprintln!("{}", crate::diagnostics::log_tail(&path)),
        Ok(false) => warn("the remote cache doesn't hold it"),
        Err(error) => warn(&format!("{error:#}")),
    }
}

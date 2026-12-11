use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};
use holbuild_core::{ActionEvent, ActionState, CacheClient, InlineBlob, file_sha256};

use crate::files::{copy_atomic, remove_if_present, write_atomic};
use crate::plan::Node;
use crate::remote::{BatchOutcome, Coordinator};
use crate::sources::Kind;
use crate::theory_specs::label;

use super::{Followed, RemoteBuild};

#[derive(Default)]
pub(super) struct EarlierLogs {
    logs: BTreeMap<String, WorkerLog>,
    retried: Option<BatchOutcome>,
}

struct WorkerLog {
    action: ActionEvent,
    ran: bool,
}

struct RestoredLog {
    path: PathBuf,
    traced: bool,
    ran: bool,
}

impl EarlierLogs {
    pub(super) fn retry(&mut self, batch: BatchOutcome) {
        self.retried = Some(batch);
    }

    pub(super) fn collect(&mut self, coordinator: &Coordinator) -> Result<()> {
        let Some(batch) = self.retried.take() else {
            return Ok(());
        };
        for action in batch.actions() {
            if action.log_sha256.is_some() && action.state == ActionState::Done {
                self.insert(action.clone());
            } else if let Some(record) = self.logs.get_mut(&action.input_key) {
                record.ran = false;
            }
        }
        for action in coordinator.late_cancelled_logs(&batch)? {
            self.insert(action);
        }
        Ok(())
    }

    fn insert(&mut self, action: ActionEvent) {
        self.logs.insert(
            action.input_key.clone(),
            WorkerLog {
                ran: action.state == ActionState::Done,
                action,
            },
        );
    }

    fn get(&self, key: &str) -> Option<(&ActionEvent, bool)> {
        self.logs
            .get(key)
            .map(|record| (&record.action, record.ran))
    }
}

impl Followed {
    pub(super) fn worker_log(&self, key: &str) -> Option<(&ActionEvent, bool)> {
        let current = self.batch.action(key);
        if let Some(action) = current.filter(|action| action.log_sha256.is_some()) {
            return Some((action, action.state == ActionState::Done));
        }
        self.earlier_logs
            .get(key)
            .map(|(action, ran)| (action, ran && current.is_none()))
    }
}

impl RemoteBuild<'_> {
    pub(super) fn restore_completed_logs(&self, followed: &Followed) -> Result<()> {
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
        let mut restored = Vec::new();
        for (index, node) in requested {
            let key = &self.specs.keys[index];
            let missing = || {
                let reported =
                    followed.batch.action(key).is_some() || followed.worker_log(key).is_some();
                let reason = if reported {
                    "could not fetch the remote build log for"
                } else {
                    "remote batch did not execute the required theory"
                };
                anyhow!("{reason} {}", label(node.source))
            };
            let (action, ran) = followed.worker_log(key).ok_or_else(missing)?;
            let path = self.fetch_log(action)?.ok_or_else(missing)?;
            restored.push(RestoredLog {
                path,
                traced: self.traced(node),
                ran,
            });
        }
        self.restore_diagnostic_logs(|key, node| {
            if self.required_log(node) {
                return None;
            }
            followed.worker_log(key).map(|(action, _)| action)
        });
        self.report_worker_logs(&restored)
    }

    pub(super) fn restore_carried_logs(
        &self,
        logs: &EarlierLogs,
        following: Option<&BatchOutcome>,
    ) {
        self.restore_diagnostic_logs(|key, _| {
            if following.is_some_and(|batch| {
                batch.action(key).is_some_and(|action| {
                    action.log_sha256.is_some() || action.state == ActionState::Failed
                })
            }) {
                return None;
            }
            logs.get(key).map(|(action, _)| action)
        });
    }

    fn restore_diagnostic_logs<'a>(
        &self,
        log: impl Fn(&str, &Node<'_>) -> Option<&'a ActionEvent>,
    ) {
        for (key, node) in self.specs.keys.iter().zip(&self.specs.plan.nodes) {
            if let Some(action) = log(key, node)
                && !self.fetch_log(action).is_ok_and(|path| path.is_some())
            {
                eprintln!(
                    "holbuild: warning: could not fetch the remote build log for {}",
                    label(node.source)
                );
            }
        }
    }

    fn report_worker_logs(&self, logs: &[RestoredLog]) -> Result<()> {
        let mode = self.specs.options.mode;
        if mode == crate::status::Mode::Json
            && std::env::var("HOLBUILD_ECHO_CHILD_LOGS").as_deref() == Ok("1")
        {
            for log in logs {
                if log.ran {
                    mode.stdout_message(&fs::read_to_string(&log.path)?)?;
                }
            }
        }
        for log in logs.iter().filter(|log| log.traced) {
            let trace = log.path.with_file_name("proof-trace.log");
            copy_atomic(&log.path, &trace)?;
            if let Ok(text) = fs::read_to_string(&log.path) {
                mode.stdout_message(&crate::diagnostics::summarize_trace(&text))?;
            }
            mode.stdout_message(&format!("proof step trace log: {}\n", trace.display()))?;
        }
        Ok(())
    }

    fn traced(&self, node: &Node<'_>) -> bool {
        self.specs.options.tracing.steps && self.specs.options.proof_enabled(node)
    }

    pub(super) fn required_log(&self, node: &Node<'_>) -> bool {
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
                Ok(None) if action.state == ActionState::Failed => {
                    let name = action
                        .theory
                        .rsplit_once(':')
                        .map_or(action.theory.as_str(), |(_, name)| name);
                    eprintln!(
                        "holbuild: warning: remote execution: could not fetch the failed theory's build log: {name}"
                    );
                }
                Err(error) if action.state == ActionState::Failed => eprintln!(
                    "holbuild: warning: remote execution: could not fetch the failed theory's build log: {}: {error:#}",
                    action.input_key
                ),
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

use std::path::Path;

use anyhow::Result;
use holbuild_core::{
    ActionSpec, CacheClient, CacheRead, RemoteAction, SpecDirective, SpecFileRole, SpecTheory,
    file_sha256, sha256_hex,
};

use crate::kv;
use crate::theory_cache::TheoryCache;
use crate::theory_keys::{dat_hash, dat_parents_match};

use super::super::path::hex_digest;
use super::policy::WorkerPolicy;
use super::spec::TheorySpec;

const HEADER: &str = "holbuild-early-cutoff-v1";

pub(super) struct Cutoff {
    pair: String,
}

impl Cutoff {
    pub(super) fn observe(action: &ActionSpec, plan: &TheorySpec<'_>, root: &Path) -> Result<Self> {
        let own = action.key_text.lines().map(|line| {
            if line.starts_with("dep=") {
                line.split_once('@').map_or(line, |(label, _)| label)
            } else {
                line
            }
        });
        let self_key = sha256_hex(kv::render(
            &std::iter::once("holbuild-remote-self-input-v1")
                .chain(own)
                .collect::<Vec<_>>(),
        ));
        let mut lines = vec!["holbuild-remote-deps-output-v1".to_owned()];
        for dependency in &plan.deps {
            let path = root.join(&dependency.stem).with_added_extension("dat");
            lines.push(format!(
                "theory-file {} {}",
                path.display(),
                dat_hash(&path)?
            ));
        }
        for dependency in &plan.deps {
            let stem = root.join(&dependency.stem);
            for extension in ["sig", "sml", "ui", "uo"] {
                let path = stem.with_added_extension(extension);
                lines.push(format!(
                    "theory-file {} {}",
                    path.display(),
                    file_sha256(&path)?
                ));
            }
        }
        lines.extend(plan.files.iter().filter_map(|row| match row {
            SpecDirective::File(SpecFileRole::Library, file) => {
                Some(format!("library {} {}", file.path, file.sha256))
            }
            _ => None,
        }));
        lines.extend(
            plan.files
                .iter()
                .filter(|row| matches!(row, SpecDirective::Library { .. }))
                .map(ToString::to_string),
        );
        let deps = sha256_hex(kv::render(&lines));
        let pair = sha256_hex(format!("{HEADER}\nself={self_key}\ndeps-output={deps}\n"));
        Ok(Self { pair })
    }

    pub(super) fn reuse(
        &self,
        cache: &TheoryCache<'_>,
        remote: &CacheClient,
        plan: &TheorySpec<'_>,
        policy: &WorkerPolicy,
        root: &Path,
    ) -> Result<bool> {
        let method = CacheRead::default();
        let Some(record) = remote.get_action(&self.pair, method, |_| true)? else {
            return Ok(false);
        };
        let mut lines = record.manifest.lines();
        if lines.next() != Some(HEADER) {
            return Ok(false);
        }
        let Some(prior) = lines
            .next()
            .and_then(|line| line.strip_prefix("input-key="))
            .filter(|key| hex_digest(key) && *key != plan.key)
        else {
            return Ok(false);
        };
        let accept = |manifest: &crate::theory_manifest::TheoryManifest| {
            manifest.check_extra_outputs(plan.extra_outputs.iter().copied())?;
            if !policy.budget.step.is_none_or(|timeout| {
                manifest
                    .metadata
                    .proof_timeout
                    .is_some_and(|built| built <= timeout)
            }) {
                anyhow::bail!("cached result's tactic timeout is too weak");
            }
            Ok(())
        };
        let Some(entry) = cache.checked(prior, false, accept)? else {
            return Ok(false);
        };
        if !entry
            .blobs
            .iter()
            .all(|sha| file_sha256(&cache.blob(sha)).is_ok_and(|hash| hash == *sha))
        {
            return Ok(false);
        }
        let manifest = crate::theory_manifest::TheoryManifest::parse(&entry.text, prior)?;
        let dat = cache.blob(&manifest.blobs["dat"]);
        if !dat_parents_match(&dat, plan.deps.iter().map(|dep| parent(root, dep)))? {
            return Ok(false);
        }
        if policy.check_only {
            return Ok(true);
        }
        cache.alias(prior, plan.key);
        if !super::cached(remote, plan, policy)? {
            return Ok(false);
        }
        eprintln!(
            "holbuild: early cutoff: {} reuses the build of {prior}",
            plan.target
        );
        Ok(true)
    }

    pub(super) fn publish(&self, cache: &CacheClient, key: &str) {
        let record = RemoteAction {
            manifest: format!("{HEADER}\ninput-key={key}\n"),
            blobs: Vec::new(),
        };
        if let Err(error) = cache.put_action(&self.pair, &record) {
            eprintln!("holbuild: warning: could not publish the early cutoff entry: {error}");
        }
    }
}

fn parent<'a>(root: &Path, dependency: &'a SpecTheory) -> (&'a str, std::path::PathBuf) {
    let name = dependency
        .target
        .rsplit_once(':')
        .map_or(dependency.target.as_str(), |(_, leaf)| leaf);
    (
        name.trim_end_matches("Theory"),
        root.join(&dependency.stem).with_added_extension("dat"),
    )
}

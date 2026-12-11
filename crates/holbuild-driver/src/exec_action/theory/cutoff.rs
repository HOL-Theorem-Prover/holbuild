use std::collections::BTreeSet;
use std::io;
use std::path::Path;

use anyhow::Result;
use holbuild_core::{
    ActionSpec, CacheClient, CacheRead, RemoteAction, SpecDirective, SpecFileRole, SpecLoad,
    SpecTheory, file_sha256, sha256_hex,
};

use crate::kv;
use crate::theory_cache::TheoryCache;
use crate::theory_keys::{dat_hash, dat_parents_match};

use super::super::inputs::LightInputs;
use super::super::path::hex_digest;
use super::policy::WorkerPolicy;
use super::spec::TheorySpec;

const HEADER: &str = "holbuild-early-cutoff-v1";

pub(super) struct Cutoff {
    pair: String,
    deps: String,
}

impl Cutoff {
    pub(super) fn observe(
        action: &ActionSpec,
        plan: &TheorySpec<'_>,
        root: &Path,
        light: Option<&LightInputs>,
    ) -> Result<Self> {
        let own = action.key_text.lines().map(unkeyed_dep);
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
                input_hash(light, &path, dat_hash)?
            ));
        }
        for dependency in &plan.deps {
            let stem = root.join(&dependency.stem);
            for extension in ["sig", "sml", "ui", "uo"] {
                let path = stem.with_added_extension(extension);
                lines.push(format!(
                    "theory-file {} {}",
                    path.display(),
                    input_hash(light, &path, file_sha256)?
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
        Ok(Self { pair, deps })
    }

    pub(super) fn context(
        &self,
        action: &ActionSpec,
        plan: &TheorySpec<'_>,
        skipped: &[(SpecLoad, &str)],
    ) -> String {
        let stems: BTreeSet<_> = skipped
            .iter()
            .filter_map(|(kind, name)| (*kind == SpecLoad::Object).then_some(*name))
            .collect();
        let mut removed: BTreeSet<_> = skipped
            .iter()
            .filter_map(|(kind, name)| match kind {
                SpecLoad::Theory => Some(format!("dep=HOL:{name}")),
                SpecLoad::Library => Some(format!("dep=HOLLIB:{name}")),
                SpecLoad::Object => None,
            })
            .collect();
        for row in &plan.deps {
            if stems.contains(row.stem.as_str()) {
                removed.insert(format!("dep={}", row.target));
            }
        }
        for row in &plan.files {
            if let SpecDirective::Library { stem, target, .. } = row
                && stems.contains(stem.as_str())
            {
                removed.insert(format!("dep={target}"));
            }
        }
        let toolchain = kv::find(&action.key_text, "toolchain").unwrap_or_default();
        let mut lines = vec![
            "holbuild-remote-dependency-context-v2".to_owned(),
            format!("toolchain={toolchain}"),
            format!("deps-output={}", self.deps),
        ];
        lines.extend(
            action
                .key_text
                .lines()
                .filter(|line| line.starts_with("dep="))
                .map(unkeyed_dep)
                .filter(|line| !removed.contains(*line))
                .map(str::to_owned),
        );
        sha256_hex(kv::render(&lines))
    }

    pub(super) fn reuse(
        &self,
        cache: &TheoryCache<'_>,
        remote: &CacheClient,
        plan: &TheorySpec<'_>,
        policy: &WorkerPolicy,
        root: &Path,
        light: Option<&LightInputs>,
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
        if !dat_parents_match(
            &cache.blob(&manifest.blobs["dat"]),
            plan.deps.iter().map(|dep| parent(root, dep)),
            |path| input_hash(light, path, dat_hash),
        )? {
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

pub(super) fn input_hash(
    light: Option<&LightInputs>,
    path: &Path,
    hash: impl FnOnce(&Path) -> io::Result<String>,
) -> io::Result<String> {
    light
        .and_then(|light| light.hash(path))
        .map_or_else(|| hash(path), |known| Ok(known.to_owned()))
}

fn unkeyed_dep(line: &str) -> &str {
    if line.starts_with("dep=") {
        line.split_once('@').map_or(line, |(target, _)| target)
    } else {
        line
    }
}

pub(super) fn parent<'a>(root: &Path, dependency: &'a SpecTheory) -> (&'a str, std::path::PathBuf) {
    let name = dependency
        .target
        .rsplit_once(':')
        .map_or(dependency.target.as_str(), |(_, leaf)| leaf);
    (
        name.trim_end_matches("Theory"),
        root.join(&dependency.stem).with_added_extension("dat"),
    )
}

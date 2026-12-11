use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{
    ActionFailure, MissingInput, MissingKind, SpecDirective, SpecTheory, sha256_hex,
};

use crate::theory_cache::TheoryCache;
use crate::theory_keys::theory_digest;
use crate::theory_manifest::{DAT_TOKEN, TheoryManifest};

use super::WorkerFiles;
use crate::exec_action::{Failure, missing_theory};

pub(in crate::exec_action) struct LightInputs {
    hashes: BTreeMap<PathBuf, String>,
    pub(in crate::exec_action) uninstalled: u64,
}

impl LightInputs {
    pub(in crate::exec_action) fn hash(&self, path: &Path) -> Option<&str> {
        self.hashes.get(path).map(String::as_str)
    }
}

impl WorkerFiles<'_> {
    pub(in crate::exec_action) fn light_inputs(
        &self,
        cache: &TheoryCache<'_>,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
    ) -> Result<Option<LightInputs>> {
        let mut light = LightInputs {
            hashes: BTreeMap::new(),
            uninstalled: 0,
        };
        for dep in dependencies {
            let stem = self.stem(dep);
            {
                let mut resident = self.resident.lock().expect("action resident");
                let path = self.local.action(&dep.key).join("manifest");
                if resident.keep_theory(&stem, &dep.target, &dep.key, &path)?
                    && let Some(hashes) = resident.cutoff_hashes(&stem)
                {
                    light.hashes.extend(hashes);
                    continue;
                }
                resident.forget(&stem)?;
            }
            light.uninstalled += 1;
            let Some(hashes) = self
                .light_theory(cache, dep, dependencies, directives)
                .map_err(|error| {
                    let text = error.to_string();
                    if !text.contains("cache manifest contains transient stage mldep") {
                        return error;
                    }
                    Failure {
                        kind: ActionFailure::InputMissing,
                        message: format!(
                            "dependency {} ({}) is not restorable from the cache: {error:#}",
                            dep.target, dep.key
                        ),
                        missing: vec![MissingInput {
                            kind: MissingKind::Theory,
                            key: dep.key.clone(),
                        }],
                        memory_cause: None,
                    }
                    .into()
                })?
            else {
                return Ok(None);
            };
            light.hashes.extend(hashes);
        }
        Ok(Some(light))
    }

    fn light_theory(
        &self,
        cache: &TheoryCache<'_>,
        dep: &SpecTheory,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
    ) -> Result<Option<Vec<(PathBuf, String)>>> {
        let entry = cache
            .checked(&dep.key, true, |_| Ok(()))?
            .ok_or_else(|| missing_theory(dep.key.clone()))?;
        let manifest = TheoryManifest::parse(&entry.text, &dep.key)?;
        let stem = self.stem(dep);
        let sml = stem.with_added_extension("sml");
        let dat = stem.with_added_extension("dat");
        let hash = &manifest.blobs["sml"];
        let raw = fs::read_to_string(self.local.blob(hash))
            .ok()
            .filter(|text| sha256_hex(text) == *hash);
        let raw = if let Some(text) = raw {
            text
        } else {
            let stage = tempfile::tempdir_in(self.root)?;
            let path = stage.path().join("dependency.sml");
            self.install_blob(hash, None, &path)?;
            fs::read_to_string(path)?
        };
        let text = raw.replace(DAT_TOKEN, &dat.to_string_lossy());
        let Some(dat_hash) = theory_digest(&text).map(str::to_owned) else {
            return Ok(None);
        };
        let mut hashes = vec![
            (dat, dat_hash),
            (sml, sha256_hex(text)),
            (
                stem.with_added_extension("sig"),
                manifest.blobs["sig"].clone(),
            ),
        ];
        hashes.extend(
            self.theory_objects(&stem, dependencies, directives, &manifest.metadata)?
                .into_iter()
                .map(|(path, text)| (path, sha256_hex(text))),
        );
        Ok(Some(hashes))
    }
}

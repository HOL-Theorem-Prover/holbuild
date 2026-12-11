use std::collections::{BTreeMap, BTreeSet};

use anyhow::Result;
use holbuild_core::{
    ActionFailure, MissingInput, MissingKind, SpecDirective, SpecLoad, SpecTheory,
};

use crate::exec_action::{Failure, missing_theory};
use crate::files::{copy_atomic, write_atomic};
use crate::outputs::hol_objs_copy;
use crate::theory_cache::{MissingCacheBlob, TheoryCache, TheoryFiles, TheoryPolicy};

use super::super::path::safe_relative;
use super::{HydratePhases, WorkerFiles};

impl WorkerFiles<'_> {
    pub(in crate::exec_action) fn restore_dependencies(
        &self,
        cache: &TheoryCache<'_>,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
        phases: &HydratePhases,
    ) -> Result<u64> {
        DependencyRestore {
            files: self,
            cache,
            dependencies,
            directives,
            phases,
        }
        .restore()
    }
}

struct DependencyRestore<'a, 'cache> {
    files: &'a WorkerFiles<'cache>,
    cache: &'a TheoryCache<'a>,
    dependencies: &'a [&'a SpecTheory],
    directives: &'a [&'a SpecDirective],
    phases: &'a HydratePhases,
}

impl<'a> DependencyRestore<'a, '_> {
    fn restore(&self) -> Result<u64> {
        let stale = self.phases.measure("hydcheck", || -> Result<Vec<_>> {
            let mut stale = Vec::new();
            let mut resident = self.files.resident.lock().expect("action resident");
            for &dep in self.dependencies {
                let stem = self.files.stem(dep);
                let manifest = self.files.local.action(&dep.key).join("manifest");
                if !resident.keep_theory(&stem, &dep.target, &dep.key, &manifest)? {
                    stale.push(dep);
                }
            }
            Ok(stale)
        })?;
        let installed = u64::try_from(stale.len()).unwrap_or(u64::MAX);
        self.install_all(&stale)?;
        let direct = loaded_stems(self.directives);
        self.refresh(false, |dep| {
            direct.contains(dep.stem.as_str()) && !self.cache.was_hydrated(&dep.key)
        })?;
        let mut misfits = self.misfits()?;
        if !misfits.is_empty() && self.refresh(true, |_| true)? {
            misfits = self.misfits()?;
        }
        if let Some(first) = misfits.first() {
            return Err(Failure {
                kind: ActionFailure::InputMissing,
                message: format!(
                    "dependency {} does not match its parents in the cache{}",
                    first.target,
                    more(misfits.len() - 1)
                ),
                missing: misfits
                    .iter()
                    .map(|dep| MissingInput {
                        kind: MissingKind::Theory,
                        key: dep.key.clone(),
                    })
                    .collect(),
                memory_cause: None,
            }
            .into());
        }
        Ok(installed)
    }

    fn refresh(&self, revalidate: bool, want: impl Fn(&SpecTheory) -> bool) -> Result<bool> {
        let dropped = self.phases.measure("hydstale", || -> Result<Vec<_>> {
            let mut dropped = Vec::new();
            for &dep in self.dependencies.iter().filter(|dep| want(dep)) {
                if self.cache.drop_stale_worker_input(&dep.key, revalidate)? {
                    dropped.push(dep);
                }
            }
            Ok(dropped)
        })?;
        if dropped.is_empty() {
            return Ok(false);
        }
        self.install_all(&dropped)?;
        Ok(true)
    }

    fn misfits(&self) -> Result<Vec<&'a SpecTheory>> {
        self.phases.measure("hydmisfit", || {
            self.files
                .resident
                .lock()
                .expect("action resident")
                .misfit_dependencies(self.dependencies)
        })
    }

    fn install_all(&self, dependencies: &[&SpecTheory]) -> Result<()> {
        self.phases.measure("hydinst", || {
            {
                let mut resident = self.files.resident.lock().expect("action resident");
                for dep in dependencies {
                    resident.forget(&self.files.stem(dep))?;
                }
            }
            let mut missing: Option<Failure> = None;
            let mut additional = 0;
            for dep in dependencies {
                if let Err(error) = self.install(dep) {
                    let mut failure = error.downcast::<Failure>()?;
                    if failure.kind != ActionFailure::InputMissing {
                        return Err(failure.into());
                    }
                    if let Some(first) = &mut missing {
                        first.missing.append(&mut failure.missing);
                        additional += 1;
                    } else {
                        missing = Some(failure);
                    }
                }
            }
            if let Some(mut failure) = missing {
                failure.message.push_str(&more(additional));
                return Err(failure.into());
            }
            Ok(())
        })
    }

    fn install(&self, dep: &SpecTheory) -> Result<()> {
        let stem = self.files.stem(dep);
        let policy = TheoryPolicy {
            timeout: None,
            allow_timeout_discrepancy: true,
            require_trace: false,
            required: true,
        };
        let files = TheoryFiles {
            sig: &stem.with_added_extension("sig"),
            sml: &stem.with_added_extension("sml"),
            dat: &stem.with_added_extension("dat"),
            trace: &stem.with_added_extension("tr.gz"),
            extra: None,
        };
        let entry = match self
            .cache
            .restore_entry(&dep.key, &dep.target, &policy, &files, |_| Ok(()))
        {
            Ok(Some(entry)) => entry,
            Ok(None) => return Err(missing_theory(dep.key.clone())),
            Err(error) if error.is::<MissingCacheBlob>() => {
                return Err(Failure {
                    kind: ActionFailure::InputMissing,
                    message: format!(
                        "dependency {} ({}) is not restorable from the cache: {error}",
                        dep.target, dep.key,
                    ),
                    missing: vec![MissingInput {
                        kind: MissingKind::Theory,
                        key: dep.key.clone(),
                    }],
                    memory_cause: None,
                }
                .into());
            }
            Err(error) => return Err(error),
        };
        let metadata = &entry.manifest.metadata;
        for (path, text) in
            self.files
                .theory_objects(&stem, self.dependencies, self.directives, metadata)?
        {
            write_atomic(&path, &text)?;
            write_atomic(&hol_objs_copy(&path), &text)?;
        }
        let extras = self
            .files
            .root
            .join(".holbuild/action-extra")
            .join(&dep.key);
        for (role, digest) in &entry.manifest.blobs {
            if let Some(name) = role.strip_prefix("extra:") {
                let name = crate::analysis::unescape(name);
                safe_relative(&name)?;
                copy_atomic(&self.files.local.blob(digest), &extras.join(name))?;
            }
        }
        self.files
            .resident
            .lock()
            .expect("action resident")
            .theory(stem, &dep.target, &dep.key, entry.source, metadata)?;
        Ok(())
    }
}

fn more(additional: usize) -> String {
    if additional == 0 {
        String::new()
    } else {
        format!(" (and {additional} more)")
    }
}

fn loaded_stems<'a>(directives: &[&'a SpecDirective]) -> BTreeSet<&'a str> {
    let mut libraries = BTreeMap::<&str, Vec<&str>>::new();
    let mut pending = Vec::new();
    for line in directives {
        match line {
            SpecDirective::Library { stem, loads, .. } => libraries
                .entry(stem)
                .or_default()
                .extend(loads.iter().map(String::as_str)),
            SpecDirective::Load(SpecLoad::Object, stem) => pending.push(stem.as_str()),
            _ => {}
        }
    }
    let mut seen = BTreeSet::new();
    while let Some(stem) = pending.pop() {
        if seen.insert(stem)
            && let Some(loads) = libraries.get(stem)
        {
            pending.extend(loads);
        }
    }
    seen
}

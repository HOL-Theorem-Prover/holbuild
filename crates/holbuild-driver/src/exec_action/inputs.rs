use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{
    ActionSpec, LibraryObject, SpecDirective, SpecFile, SpecFileRole, SpecLoad, SpecTheory,
};

use crate::files::write_atomic;
use crate::kv;
use crate::outputs::hol_objs_copy;
use crate::remote::CacheClient;
use crate::theory_cache::{TheoryCache, TheoryFiles, TheoryPolicy};

use super::{missing, missing_theory, reject};

pub(super) struct WorkerFiles<'a> {
    root: &'a Path,
    cache: &'a CacheClient,
    inline: BTreeMap<String, &'a Path>,
}

impl<'a> WorkerFiles<'a> {
    pub(super) fn with_inline(
        root: &'a Path,
        cache: &'a CacheClient,
        inline: BTreeMap<String, &'a Path>,
    ) -> Self {
        Self {
            root,
            cache,
            inline,
        }
    }

    pub(super) fn from_inputs(
        root: &'a Path,
        cache: &'a CacheClient,
        paths: &'a [PathBuf],
    ) -> Result<Self> {
        let inline = paths
            .iter()
            .map(|path| Ok((holbuild_core::file_sha256(path)?, path.as_path())))
            .collect::<Result<_>>()?;
        Ok(Self::with_inline(root, cache, inline))
    }

    pub(super) fn install_file(&self, file: &SpecFile, destination: &Path) -> Result<()> {
        if let Some(path) = self.inline.get(&file.sha256) {
            if fs::metadata(path)?.len() != file.size {
                return Err(reject(format!(
                    "inline blob {} has the wrong size",
                    file.sha256
                )));
            }
            fs::create_dir_all(destination.parent().expect("a staged file has a parent"))?;
            fs::copy(path, destination)?;
        } else if !self
            .cache
            .fetch_blob(&file.sha256, Some(file.size), destination)?
        {
            return Err(missing(file.sha256.clone()));
        }
        Ok(())
    }

    pub(super) fn dependency_bundle(&self, action: &ActionSpec) -> Result<Vec<SpecDirective>> {
        let mut bundles = action.directives.iter().filter_map(|line| match line {
            SpecDirective::DepsBundle(hash) => Some(hash),
            _ => None,
        });
        let Some(hash) = bundles.next() else {
            return Ok(Vec::new());
        };
        if bundles.next().is_some() {
            return Err(reject("the spec has more than one deps-bundle"));
        }
        let path = self.root.join(".holbuild/deps-bundle");
        if let Some(inline) = self.inline.get(hash) {
            fs::create_dir_all(path.parent().expect("deps bundle has a parent"))?;
            fs::copy(inline, &path)?;
        } else if !self.cache.fetch_blob(hash, None, &path)? {
            return Err(missing(hash.clone()));
        }
        let text = fs::read_to_string(path)?;
        text.lines()
            .map(|line| line.parse().map_err(reject))
            .collect()
    }

    pub(super) fn stage_theory_inputs(
        &self,
        stage: &Path,
        source: &SpecFile,
        lines: &[&SpecDirective],
        extra: &[&str],
    ) -> Result<()> {
        for line in lines {
            if let SpecDirective::File(SpecFileRole::Input, file) = line {
                self.install_file(file, &stage.join(&file.path))?;
            }
        }
        let dir = Path::new(&source.path).parent().unwrap_or(Path::new(""));
        self.install_file(source, &stage.join(&source.path))?;
        for extra in extra {
            let path = stage.join(dir).join(extra);
            fs::create_dir_all(path.parent().expect("extra output has a parent"))?;
        }
        Ok(())
    }

    pub(super) fn restore_dependencies(
        &self,
        cache: &TheoryCache<'_>,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
    ) -> Result<()> {
        let policy = TheoryPolicy {
            timeout: None,
            allow_timeout_discrepancy: true,
            require_trace: false,
            required: true,
        };
        for dep in dependencies {
            let stem = self.stem(dep);
            let sig = stem.with_added_extension("sig");
            let sml = stem.with_added_extension("sml");
            let files = TheoryFiles {
                sig: &sig,
                sml: &sml,
                dat: &stem.with_added_extension("dat"),
                trace: &stem.with_added_extension("tr.gz"),
                extra: None,
            };
            let metadata = cache
                .restore(&dep.key, &dep.target, &policy, &files, |_| Ok(()))?
                .ok_or_else(|| missing_theory(dep.key.clone()))?;
            self.theory_objects(&stem, &sig, &sml, dependencies, directives, &metadata)?;
        }
        Ok(())
    }

    fn theory_objects(
        &self,
        stem: &Path,
        sig: &Path,
        sml: &Path,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
        metadata: &crate::theory_manifest::TheoryMetadata,
    ) -> Result<()> {
        let parent_loads = metadata.parents.iter().map(|name| format!("{name}Theory"));
        let loads = parent_loads.chain(metadata.mldeps.iter().cloned());
        let mut stems: Vec<_> = loads
            .map(|name| {
                let theory = dependencies.iter().find(|dep| {
                    dep.target
                        .rsplit_once(':')
                        .is_some_and(|(_, logical)| logical == name)
                });
                if let Some(dep) = theory {
                    return self.stem(dep).display().to_string();
                }
                for line in directives {
                    if let SpecDirective::Library { target, stem, .. } = line
                        && target
                            .rsplit_once(':')
                            .is_some_and(|(_, logical)| logical == name)
                    {
                        return self.resolve(stem);
                    }
                }
                name
            })
            .collect();
        stems.push(sml.display().to_string());
        for (path, text) in [
            (
                stem.with_added_extension("ui"),
                format!("{}\n", sig.display()),
            ),
            (stem.with_added_extension("uo"), kv::render(&stems)),
        ] {
            write_atomic(&path, &text)?;
            write_atomic(&hol_objs_copy(&path), &text)?;
        }
        Ok(())
    }

    pub(super) fn library_inputs(&self, directives: &[&SpecDirective]) -> Result<()> {
        for line in directives {
            match line {
                SpecDirective::File(SpecFileRole::Library, file) => {
                    self.install_file(file, &self.root.join(&file.path))?;
                }
                SpecDirective::Library {
                    stem,
                    object,
                    loads,
                    ..
                } => {
                    let extension = match object {
                        LibraryObject::Implementation => "uo",
                        LibraryObject::Signature => "ui",
                    };
                    let paths = loads
                        .iter()
                        .map(|load| self.resolve(load))
                        .collect::<Vec<_>>();
                    let text = kv::render(&paths);
                    let path = self.root.join(stem).with_added_extension(extension);
                    write_atomic(&path, &text)?;
                    write_atomic(&hol_objs_copy(&path), &text)?;
                }
                _ => {}
            }
        }
        Ok(())
    }

    pub(super) fn load_names<'b>(
        &self,
        loads: impl IntoIterator<Item = &'b SpecDirective>,
    ) -> Vec<String> {
        loads
            .into_iter()
            .filter_map(|line| match line {
                SpecDirective::Load(SpecLoad::Object, stem) => {
                    Some(self.root.join(stem).display().to_string())
                }
                SpecDirective::Load(_, name) => Some(name.clone()),
                _ => None,
            })
            .collect()
    }

    pub(super) fn load_directories(
        &self,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
    ) -> Vec<PathBuf> {
        let stems =
            dependencies
                .iter()
                .map(|dep| dep.stem.as_str())
                .chain(directives.iter().filter_map(|line| match line {
                    SpecDirective::Library { stem, .. } => Some(stem.as_str()),
                    _ => None,
                }));
        let directories: std::collections::BTreeSet<_> = stems
            .filter_map(|stem| {
                Path::new(stem)
                    .parent()
                    .map(|directory| self.root.join(directory))
            })
            .collect();
        directories.into_iter().collect()
    }

    pub(super) fn run_load(&self, name: &str, directives: &[&SpecDirective]) -> Result<String> {
        if let Some(name) = name.strip_prefix("HOLLIB:") {
            return Ok(name.to_owned());
        }
        directives
            .iter()
            .find_map(|line| match line {
                SpecDirective::Library { target, stem, .. } if target == name => {
                    Some(self.resolve(stem))
                }
                _ => None,
            })
            .ok_or_else(|| reject(format!("run-load {name} names no library of the spec")))
    }

    fn stem(&self, dep: &SpecTheory) -> PathBuf {
        self.root.join(&dep.stem)
    }

    fn resolve(&self, name: &str) -> String {
        if name.starts_with(".holbuild/") {
            self.root.join(name).display().to_string()
        } else {
            name.to_owned()
        }
    }
}

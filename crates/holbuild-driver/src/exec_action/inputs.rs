use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{
    ActionSpec, LibraryObject, SpecDirective, SpecFile, SpecFileRole, SpecLoad, SpecTheory,
    file_sha256,
};

use crate::cancellation::Cancellation;
use crate::files::{copy_atomic, write_atomic};
use crate::fs_cache::{FileCache, touch};
use crate::kv;
use crate::outputs::hol_objs_copy;
use crate::outputs::resolve_generated_loads;
use crate::plan::LoadOrder;
use crate::remote::CacheClient;
use crate::theory_cache::{TheoryCache, TheoryFiles, TheoryPolicy};

use super::path::hex_digest;
use super::{missing, missing_theory, reject};

pub(super) struct WorkerFiles<'a> {
    pub(super) root: &'a Path,
    pub(super) cache: &'a CacheClient,
    pub(super) local: FileCache<'a>,
    pub(super) cancel: &'a Cancellation,
}

impl<'a> WorkerFiles<'a> {
    pub(super) fn new(
        root: &'a Path,
        cache: &'a CacheClient,
        cache_dir: &'a Path,
        cancel: &'a Cancellation,
    ) -> Self {
        Self {
            root,
            cache,
            local: FileCache { root: cache_dir },
            cancel,
        }
    }

    pub(super) fn seed(&self, paths: &[PathBuf]) -> Result<()> {
        for path in paths {
            self.local.publish_blob(&file_sha256(path)?, path)?;
        }
        Ok(())
    }

    pub(super) fn install_file(&self, file: &SpecFile, destination: &Path) -> Result<()> {
        self.install_blob(&file.sha256, Some(file.size), destination)
    }

    fn install_blob(&self, hash: &str, size: Option<u64>, path: &Path) -> Result<()> {
        self.cancel.check()?;
        let local = self.local.blob(hash);
        match copy_atomic(&local, path) {
            Ok(()) if file_sha256(path)? == hash => {
                if let Some(size) = size
                    && fs::metadata(path)?.len() != size
                {
                    return Err(reject(format!("blob {hash} has the wrong size")));
                }
                touch(&local).ok();
                return Ok(());
            }
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        if !self.cache.fetch_blob(hash, size, path)? {
            return Err(missing(hash.to_owned()));
        }
        self.local.publish_blob(hash, path)
    }

    pub(super) fn dependency_bundle(&self, action: &ActionSpec) -> Result<Vec<SpecDirective>> {
        let mut bundles = action.directives.iter().filter_map(|line| match line {
            SpecDirective::DepsBundle(hash) => Some(hash),
            _ => None,
        });
        let Some(hash) = bundles.next() else {
            return Ok(Vec::new());
        };
        if !hex_digest(hash) {
            return Err(reject("deps-bundle is not a SHA-256"));
        }
        if bundles.next().is_some() {
            return Err(reject("the spec has more than one deps-bundle"));
        }
        let path = self.root.join(".holbuild/deps-bundle");
        self.install_blob(hash, None, &path)?;
        let text = fs::read_to_string(path)?;
        text.lines()
            .map(|line| match line.parse() {
                Ok(
                    directive @ (SpecDirective::File(SpecFileRole::Library, _)
                    | SpecDirective::Theory(_)
                    | SpecDirective::Library { .. }
                    | SpecDirective::Order { .. }
                    | SpecDirective::Load(_, _)),
                ) => Ok(directive),
                _ => Err(reject(format!(
                    "not a dependency line in deps-bundle: {line}"
                ))),
            })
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
        let mut stems = resolve_generated_loads(metadata.load_names(), |name| {
            self.resolve_load(name, dependencies, directives)
        })?;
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

    fn resolve_load(
        &self,
        name: &str,
        dependencies: &[&SpecTheory],
        directives: &[&SpecDirective],
    ) -> Result<Option<(LoadOrder, String)>> {
        let libraries = directives.iter().filter_map(|line| match line {
            SpecDirective::Library { target, stem, .. } => Some((target.as_str(), stem.as_str())),
            _ => None,
        });
        let Some((target, stem)) = dependencies
            .iter()
            .map(|dep| (dep.target.as_str(), dep.stem.as_str()))
            .chain(libraries)
            .find(|(target, _)| {
                target
                    .rsplit_once(':')
                    .is_some_and(|(_, logical)| logical == name)
            })
        else {
            return Ok(None);
        };
        let (tier, package, dir) = directives
            .iter()
            .find_map(|line| match line {
                SpecDirective::Order {
                    target: ordered,
                    tier,
                    package,
                    dir,
                } if ordered == target => Some((*tier, package, dir)),
                _ => None,
            })
            .ok_or_else(|| reject(format!("spec has no load order for {name}")))?;
        let tier = usize::try_from(tier).map_err(|_| reject("invalid load order tier"))?;
        let field = |text: &str| {
            if text == "." {
                String::new()
            } else {
                text.to_owned()
            }
        };
        let order = (tier, field(package), field(dir), name.to_owned());
        Ok(Some((order, self.resolve(stem))))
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

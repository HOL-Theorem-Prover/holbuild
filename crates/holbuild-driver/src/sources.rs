mod observations;
mod overlay;

pub(crate) use observations::{Observation, Observations};
pub(crate) use overlay::{OutputRoot, discoverable_generated_source};

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};

use crate::kv;
use crate::project::{
    self, ActionRules, GeneratorDiagnostics, GeneratorUse, Generators, SourceSelection,
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Kind {
    Sml,
    Sig,
    TheoryScript,
}

impl Kind {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Sml => "sml",
            Self::Sig => "sig",
            Self::TheoryScript => "theory",
        }
    }

    pub(crate) fn object_extension(self) -> &'static str {
        match self {
            Self::Sml | Self::TheoryScript => "uo",
            Self::Sig => "ui",
        }
    }

    pub(crate) fn artifacts(self, has_signature: bool) -> Artifacts {
        match self {
            Self::Sml if has_signature => Artifacts::Implementation,
            Self::Sml => Artifacts::SmlModule,
            Self::Sig => Artifacts::Signature,
            Self::TheoryScript => Artifacts::Theory,
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Artifacts {
    SmlModule,
    Implementation,
    Signature,
    Theory,
}

pub(crate) struct Object {
    pub(crate) extension: &'static str,
    pub(crate) text: String,
}

impl Artifacts {
    /// The objects, given the paths or names loaded before the source.
    pub(crate) fn objects(self, mut loads: Vec<String>, source: &Path) -> Vec<Object> {
        let extension = match self {
            Self::Theory => return Vec::new(),
            Self::Signature => "ui",
            Self::SmlModule | Self::Implementation => "uo",
        };
        loads.push(source.display().to_string());
        let mut objects = vec![Object {
            extension,
            text: kv::render(&loads),
        }];
        if matches!(self, Self::SmlModule) {
            objects.push(Object {
                extension: "ui",
                text: kv::render::<&str>(&[]),
            });
        }
        objects
    }
}

/// A package: where its sources and objects are, and where its loads sort.
pub(crate) struct Package {
    pub(crate) name: String,
    pub(crate) root: PathBuf,
    pub(crate) obj_dir: PathBuf,
    pub(crate) actions: Arc<BTreeMap<String, ActionRules>>,
    pub(crate) generators: Arc<Generators>,
    pub(crate) generator_diagnostics: GeneratorDiagnostics,
    /// Loads sort by tier first; HOL's own objects come before every package's.
    pub(crate) tier: usize,
    pub(crate) is_project_root: bool,
    pub(crate) toolchain_dir: Option<PathBuf>,
    pub(crate) extra_outputs: Option<OutputRoot>,
}

/// One source file of a package.
pub(crate) struct Source {
    pub(crate) package: Arc<Package>,
    /// Package-root-relative, `/`-separated.
    pub(crate) relative_path: String,
    pub(crate) logical: String,
    pub(crate) kind: Kind,
    pub(crate) path: PathBuf,
}

impl Source {
    /// The file name without its extension, under the source's directory.
    pub(crate) fn relative_stem(&self) -> &str {
        self.relative_path
            .rsplit_once('.')
            .map_or(self.relative_path.as_str(), |(stem, _)| stem)
    }

    pub(crate) fn relative_dir(&self) -> &str {
        self.relative_path
            .rsplit_once('/')
            .map_or("", |(dir, _)| dir)
    }

    pub(crate) fn rules(&self) -> Option<&ActionRules> {
        self.package.actions.get(&self.logical)
    }

    pub(crate) fn prepare(&self) -> Result<GeneratorUse> {
        if self
            .path
            .starts_with(self.package.obj_dir.with_file_name("extra-outputs"))
        {
            return Ok(GeneratorUse::default());
        }
        self.prepare_inputs(|output| output == self.relative_path)
    }

    pub(crate) fn prepare_inputs(&self, wanted: impl Fn(&str) -> bool) -> Result<GeneratorUse> {
        let artifacts = self
            .package
            .obj_dir
            .parent()
            .unwrap_or(&self.package.obj_dir);
        self.package.generators.ensure(
            &self.package.root,
            artifacts,
            &self.package.name,
            self.package.generator_diagnostics,
            wanted,
        )
    }

    pub(crate) fn key(&self) -> String {
        format!(
            "{}\0{}\0{}",
            self.package.name, self.relative_path, self.logical
        )
    }

    pub(crate) fn toolchain_source_name(&self) -> Option<String> {
        self.package.toolchain_dir.as_ref().map(|directory| {
            let path = crate::project::under(directory, &self.relative_path);
            format!("$(HOLDIR)/{}", path.display())
        })
    }

    pub(crate) fn label(&self) -> String {
        format!("{}:{}", self.package.name, self.relative_path)
    }
}

/// The sources of the project's package, sorted by package and path.
pub(crate) fn discover(
    selection: &SourceSelection,
    package: &Arc<Package>,
    observed: &mut Observations,
    fixed: bool,
) -> Result<Vec<Source>> {
    let filter = Filter {
        selection,
        package,
        root: &package.root,
        fixed,
    };
    let mut sources = Vec::new();
    let generated: Vec<_> = package
        .generators
        .outputs()
        .map(|output| package.root.join(output))
        .collect();
    for member in &selection.members {
        let path = project::under(&package.root, member);
        let declared = generated.iter().filter(|output| output.starts_with(&path));
        if path.is_dir() {
            filter.scan(&path, &mut sources, observed)?;
        } else if File::open(&path).is_ok() {
            filter.add(&path, &mut sources);
        } else if declared.clone().next().is_none() {
            bail!("member does not exist: {}", path.display());
        }
        for output in declared {
            filter.add(output, &mut sources);
        }
    }
    Ok(sources)
}

pub(crate) fn order(sources: &mut Vec<Source>) -> Result<()> {
    sources.sort_by(|a, b| {
        (&a.package.name, &a.relative_path).cmp(&(&b.package.name, &b.relative_path))
    });
    sources.dedup_by(|a, b| a.package.name == b.package.name && a.relative_path == b.relative_path);
    check_unique_names(sources)
}

struct Filter<'a> {
    selection: &'a SourceSelection,
    package: &'a Arc<Package>,
    root: &'a Path,
    fixed: bool,
}

impl Filter<'_> {
    fn scan(
        &self,
        dir: &Path,
        sources: &mut Vec<Source>,
        observed: &mut Observations,
    ) -> Result<()> {
        let stamp = observed.stamp(dir, self.fixed);
        let entries = match fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => return Ok(()),
            Err(error) => {
                return Err(error).with_context(|| format!("cannot read {}", dir.display()));
            }
        };
        let mut classified = Vec::new();
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name();
            let hidden = name.as_encoded_bytes().starts_with(b".");
            let file_type = entry.file_type()?;
            let path = entry.path();
            if stamp.is_some() {
                classified.extend(observations::classified(&entry, file_type));
            }
            if file_type.is_symlink() || hidden {
                continue;
            }
            if file_type.is_dir() {
                if name != "_build" {
                    if project::has_manifest(&path) {
                        observed.boundary(&path, self.fixed);
                    } else if !self.excluded(&path) {
                        self.scan(&path, sources, observed)?;
                    }
                }
            } else if name.to_str().and_then(classify).is_some() && File::open(&path).is_ok() {
                self.add(&path, sources);
            }
        }
        if let Some(stamp) = stamp {
            observed.record(dir, stamp, classified);
        }
        Ok(())
    }

    fn add(&self, path: &Path, sources: &mut Vec<Source>) {
        let Some(file) = path.file_name().and_then(|name| name.to_str()) else {
            return;
        };
        let Some((kind, logical)) = classify(file) else {
            return;
        };
        if self.excluded(path) {
            return;
        }
        sources.push(Source {
            package: Arc::clone(self.package),
            relative_path: self.relative(path),
            logical,
            kind,
            path: path.to_path_buf(),
        });
    }

    fn relative(&self, path: &Path) -> String {
        path.strip_prefix(self.root)
            .unwrap_or(path)
            .to_string_lossy()
            .into_owned()
    }

    fn excluded(&self, path: &Path) -> bool {
        let relative = self.relative(path);
        let selection = self.selection;
        project::path_matches(&selection.excludes, &selection.exclude_globs, &relative)
    }
}

pub(crate) fn classify(file: &str) -> Option<(Kind, String)> {
    if file.ends_with("Theory.sml") || file.ends_with("Theory.sig") {
        return None;
    }
    if let Some(name) = file.strip_suffix("Script.sml") {
        return Some((Kind::TheoryScript, format!("{name}Theory")));
    }
    if let Some(name) = file.strip_suffix(".sml") {
        return Some((Kind::Sml, name.to_owned()));
    }
    file.strip_suffix(".sig")
        .map(|name| (Kind::Sig, name.to_owned()))
}

/// Two sources may share a logical name only as a module and its signature.
fn check_unique_names(sources: &[Source]) -> Result<()> {
    let mut seen: BTreeMap<&str, Vec<&Source>> = BTreeMap::new();
    for source in sources {
        let same_name = seen.entry(&source.logical).or_default();
        let conflict = same_name.iter().rev().find(|other| {
            other.package.name != source.package.name
                || !matches!(
                    (other.kind, source.kind),
                    (Kind::Sml, Kind::Sig) | (Kind::Sig, Kind::Sml)
                )
        });
        if let Some(other) = conflict {
            bail!(
                "duplicate logical name {}: {} and {}",
                source.logical,
                other.label(),
                source.label()
            );
        }
        same_name.push(source);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{Kind, classify};

    #[test]
    fn file_names_classify_by_suffix() {
        assert_eq!(classify("Util.sml"), Some((Kind::Sml, "Util".to_owned())));
        assert_eq!(classify("Util.sig"), Some((Kind::Sig, "Util".to_owned())));
        assert_eq!(
            classify("fooScript.sml"),
            Some((Kind::TheoryScript, "fooTheory".to_owned()))
        );
        assert_eq!(classify("fooTheory.sml"), None);
        assert_eq!(classify("README.md"), None);
    }
}

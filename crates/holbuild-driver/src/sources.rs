use std::collections::BTreeMap;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};

use crate::kv;
use crate::project::{self, Project};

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

    /// What building a source of this kind writes, if this build can yet.
    pub(crate) fn artifacts(self, label: &str) -> Result<Artifacts> {
        match self {
            Self::Sml => Ok(Artifacts::SmlModule),
            Self::TheoryScript => Ok(Artifacts::Theory),
            Self::Sig => bail!(
                "{label}: {} sources are not supported by this build yet",
                self.name()
            ),
        }
    }
}

/// The objects a buildable kind compiles to.
#[derive(Clone, Copy)]
pub(crate) enum Artifacts {
    /// A `.uo` listing what to load, then the source; an empty `.ui`.
    SmlModule,
    Theory,
}

/// One compiled object: its extension and contents.
pub(crate) struct Object {
    pub(crate) extension: &'static str,
    pub(crate) text: String,
}

impl Artifacts {
    /// The objects, given the paths or names loaded before the source.
    pub(crate) fn objects(self, mut loads: Vec<String>, source: &Path) -> Vec<Object> {
        match self {
            Self::Theory => Vec::new(),
            Self::SmlModule => {
                loads.push(source.display().to_string());
                vec![
                    Object {
                        extension: "uo",
                        text: kv::render(&loads),
                    },
                    Object {
                        extension: "ui",
                        text: "\n".to_owned(),
                    },
                ]
            }
        }
    }
}

/// A package: where its sources and objects are, and where its loads sort.
pub(crate) struct Package {
    pub(crate) name: String,
    pub(crate) root: PathBuf,
    pub(crate) obj_dir: PathBuf,
    /// Loads sort by tier first; HOL's own objects come before every package's.
    pub(crate) tier: u8,
}

impl Package {
    pub(crate) fn of_project(project: &Project) -> Arc<Self> {
        Arc::new(Self {
            name: project.name.clone(),
            root: project.root.clone(),
            obj_dir: project.holbuild_dir().join("obj"),
            tier: 1,
        })
    }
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

    pub(crate) fn key(&self) -> String {
        format!(
            "{}\0{}\0{}",
            self.package.name, self.relative_path, self.logical
        )
    }

    pub(crate) fn label(&self) -> String {
        format!("{}:{}", self.package.name, self.relative_path)
    }
}

/// The sources of the project's package, sorted by package and path.
pub(crate) fn discover(project: &Project, package: &Arc<Package>) -> Result<Vec<Source>> {
    let filter = Filter { project, package };
    let mut sources = Vec::new();
    for member in &project.sources.members {
        let path = project::under(&package.root, member);
        if path.is_dir() {
            filter.scan(&path, &mut sources)?;
        } else if File::open(&path).is_ok() {
            filter.add(&path, &mut sources);
        } else {
            bail!("member does not exist: {}", path.display());
        }
    }
    sources.sort_by(|a, b| {
        (&a.package.name, &a.relative_path).cmp(&(&b.package.name, &b.relative_path))
    });
    sources.dedup_by(|a, b| a.package.name == b.package.name && a.relative_path == b.relative_path);
    check_unique_names(&sources)?;
    Ok(sources)
}

struct Filter<'a> {
    project: &'a Project,
    package: &'a Arc<Package>,
}

impl Filter<'_> {
    fn scan(&self, dir: &Path, sources: &mut Vec<Source>) -> Result<()> {
        let entries =
            fs::read_dir(dir).with_context(|| format!("cannot read {}", dir.display()))?;
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name();
            let hidden = name.as_encoded_bytes().starts_with(b".");
            let file_type = entry.file_type()?;
            let path = entry.path();
            if file_type.is_symlink() || hidden {
                continue;
            }
            if file_type.is_dir() {
                let skip = name == "_build" || project::has_manifest(&path) || self.excluded(&path);
                if !skip {
                    self.scan(&path, sources)?;
                }
            } else {
                self.add(&path, sources);
            }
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
        path.strip_prefix(&self.package.root)
            .unwrap_or(path)
            .to_string_lossy()
            .into_owned()
    }

    fn excluded(&self, path: &Path) -> bool {
        let relative = self.relative(path);
        let selection = &self.project.sources;
        selection.excludes.iter().any(|prefix| {
            relative == *prefix
                || relative
                    .strip_prefix(prefix.as_str())
                    .is_some_and(|rest| rest.starts_with('/'))
        }) || selection
            .exclude_globs
            .iter()
            .any(|glob| wildcard_match(glob.as_bytes(), relative.as_bytes()))
    }
}

fn classify(file: &str) -> Option<(Kind, String)> {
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

/// `*` matches any run of characters, `/` included; `?` matches one.
fn wildcard_match(pattern: &[u8], text: &[u8]) -> bool {
    match pattern.split_first() {
        None => text.is_empty(),
        Some((b'*', rest)) => (0..=text.len()).any(|skip| wildcard_match(rest, &text[skip..])),
        Some((&head, rest)) => text.split_first().is_some_and(|(&first, tail)| {
            (head == b'?' || head == first) && wildcard_match(rest, tail)
        }),
    }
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
    use super::{Kind, classify, wildcard_match};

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

    #[test]
    fn stars_cross_directories() {
        assert!(wildcard_match(b"src/*.sml", b"src/a/b.sml"));
        assert!(wildcard_match(b"src/?.sml", b"src/a.sml"));
        assert!(!wildcard_match(b"src/?.sml", b"src/ab.sml"));
    }
}

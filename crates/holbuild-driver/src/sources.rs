use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};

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
}

/// One source file of a package.
pub(crate) struct Source {
    pub(crate) package: String,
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

    pub(crate) fn label(&self) -> String {
        format!("{}:{}", self.package, self.relative_path)
    }
}

/// The sources of the project's package, sorted by package and path.
pub(crate) fn discover(project: &Project) -> Result<Vec<Source>> {
    let filter = Filter { project };
    let mut sources = Vec::new();
    for member in &project.build.members {
        let path = project.root.join(member);
        if path.is_dir() {
            filter.scan(&path, &mut sources)?;
        } else {
            filter.add(&path, &mut sources);
        }
    }
    sources.sort_by(|a, b| (&a.package, &a.relative_path).cmp(&(&b.package, &b.relative_path)));
    sources.dedup_by(|a, b| a.package == b.package && a.relative_path == b.relative_path);
    check_unique_names(&sources)?;
    Ok(sources)
}

struct Filter<'a> {
    project: &'a Project,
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
            package: self.project.name.clone(),
            relative_path: self.relative(path),
            logical,
            kind,
            path: path.to_path_buf(),
        });
    }

    fn relative(&self, path: &Path) -> String {
        path.strip_prefix(&self.project.root)
            .unwrap_or(path)
            .to_string_lossy()
            .into_owned()
    }

    fn excluded(&self, path: &Path) -> bool {
        let relative = self.relative(path);
        let build = &self.project.build;
        build.exclude.iter().any(|prefix| {
            relative == *prefix
                || relative
                    .strip_prefix(prefix.as_str())
                    .is_some_and(|rest| rest.starts_with('/'))
        }) || build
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

fn check_unique_names(sources: &[Source]) -> Result<()> {
    let mut seen: BTreeMap<&str, &Source> = BTreeMap::new();
    for source in sources {
        if let Some(other) = seen.get(source.logical.as_str()) {
            let companions = other.package == source.package
                && matches!(
                    (other.kind, source.kind),
                    (Kind::Sml, Kind::Sig) | (Kind::Sig, Kind::Sml)
                );
            if !companions {
                bail!(
                    "duplicate logical name {}: {} and {}",
                    source.logical,
                    other.label(),
                    source.label()
                );
            }
        } else {
            seen.insert(&source.logical, source);
        }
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

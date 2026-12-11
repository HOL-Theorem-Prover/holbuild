use std::env;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use indexmap::IndexMap;
use serde::Deserialize;

use super::{check_safe_name, package_relative};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DependencyFields {
    git: Option<String>,
    rev: Option<String>,
    from: Option<String>,
    path: Option<String>,
    manifest: Option<String>,
}

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct GitDependency {
    pub(crate) git: String,
    pub(crate) rev: String,
}

#[derive(Clone, PartialEq, Eq)]
pub(super) enum Dependency {
    Git(GitDependency),
    Shim {
        from: String,
        path: String,
        manifest: String,
    },
}

impl DependencyFields {
    fn parse(self, name: &str) -> Result<Dependency> {
        let field = format!("dependencies.{name}");
        check_safe_name(&field, name)?;
        match (self.git, self.rev, self.from, self.path, self.manifest) {
            (Some(git), Some(rev), None, None, None) => {
                if rev.len() != 40
                    || !rev
                        .bytes()
                        .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
                {
                    bail!(
                        "git dependency rev must be a full 40-character lowercase hex commit: {rev}"
                    );
                }
                Ok(Dependency::Git(GitDependency { git, rev }))
            }
            (Some(_), None, ..) => bail!("{field} with git requires rev"),
            (None, Some(_), ..) => bail!("{field} with rev requires git"),
            (Some(_), Some(_), ..) => bail!("{field} git dependency may only contain git and rev"),
            (None, None, Some(from), Some(path), Some(manifest)) => {
                check_safe_name(&format!("{field}.from"), &from)?;
                package_relative(&format!("{field}.path"), &path)?;
                package_relative(&format!("{field}.manifest"), &manifest)?;
                Ok(Dependency::Shim {
                    from,
                    path,
                    manifest,
                })
            }
            (None, None, Some(_), ..) => bail!("{field} with from requires path and manifest"),
            (None, None, None, Some(_), _) => bail!("{field} path dependencies are not supported"),
            (None, None, None, None, Some(_)) => bail!("{field} manifest requires from"),
            (None, None, None, None, None) => {
                bail!("{field} must specify either git/rev or from/path/manifest")
            }
        }
    }
}

pub(super) fn parse_all(
    declarations: IndexMap<String, DependencyFields>,
) -> Result<IndexMap<String, Dependency>> {
    let dependencies = declarations
        .into_iter()
        .map(|(name, fields)| {
            let dependency = fields.parse(&name)?;
            Ok((name, dependency))
        })
        .collect::<Result<IndexMap<_, _>>>()?;
    for (name, dependency) in &dependencies {
        if let Dependency::Shim { from, .. } = dependency {
            match dependencies.get(from) {
                Some(Dependency::Git(_)) => {}
                Some(Dependency::Shim { .. }) => {
                    bail!(
                        "dependencies.{name} from dependency must refer to a direct git dependency: {from}"
                    );
                }
                None => bail!("dependencies.{name} from dependency is unknown: {from}"),
            }
        }
    }
    Ok(dependencies)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct OverrideFields {
    path: Option<String>,
    git: Option<String>,
}

#[derive(Clone)]
pub(super) enum Override {
    Path(PathBuf),
    Git(String),
}

impl OverrideFields {
    pub(super) fn parse(self, root: &Path, name: &str) -> Result<Override> {
        let field = format!("overrides.{name}");
        check_safe_name(&field, name)?;
        if name == "hol" {
            bail!(
                "dependencies.hol cannot be overridden; point dependencies.hol.git at a local repository (an absolute path or file:// URL) instead"
            );
        }
        let path = self
            .path
            .map(|path| expand_env(&path, &format!("{field}.path")))
            .transpose()?;
        let git = self
            .git
            .map(|git| expand_env(&git, &format!("{field}.git")))
            .transpose()?;
        match (path, git) {
            (Some(path), None) => Ok(Override::Path(super::under(root, &path))),
            (None, Some(git)) if !git.starts_with(['.', '/']) && git.contains(':') => {
                Ok(Override::Git(git))
            }
            (None, Some(git)) => Ok(Override::Git(
                super::under(root, &git).to_string_lossy().into_owned(),
            )),
            (Some(_), Some(_)) => bail!("{field} must specify only one of path or git"),
            (None, None) => bail!("{field} requires path or git"),
        }
    }
}

fn expand_env(text: &str, field: &str) -> Result<String> {
    let mut expanded = String::new();
    let mut rest = text;
    while let Some((literal, suffix)) = rest.split_once('$') {
        expanded.push_str(literal);
        let (name, tail) = if let Some(braced) = suffix.strip_prefix('{') {
            braced.split_once('}').ok_or_else(|| {
                anyhow::anyhow!("{field} contains unterminated ${{...}} reference")
            })?
        } else {
            let stop = suffix
                .bytes()
                .position(|byte| !byte.is_ascii_alphanumeric() && byte != b'_')
                .unwrap_or(suffix.len());
            if stop == 0 {
                expanded.push('$');
                rest = suffix;
                continue;
            }
            suffix.split_at(stop)
        };
        if name.is_empty() {
            bail!("{field} contains empty environment variable reference");
        }
        let value = env::var(name)
            .map_err(|_| anyhow::anyhow!("{field} references unset environment variable {name}"))?;
        expanded.push_str(&value);
        rest = tail;
    }
    expanded.push_str(rest);
    Ok(expanded)
}

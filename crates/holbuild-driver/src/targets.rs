//! The sources a build starts from: the command line's targets, else the
//! package's roots, else every source of the package.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow, bail};

use crate::project::{self, SourceSelection};
use crate::sources::{Kind, Source};

/// The words `holbuild` takes as commands, offered when a first word that
/// may be a mistyped command names no target.
pub(crate) const COMMANDS: [&str; 17] = [
    "build",
    "context",
    "repl",
    "run",
    "execution-plan",
    "check",
    "buildhol",
    "heap",
    "executable",
    "clean",
    "export",
    "import",
    "gc",
    "cache",
    "action-spec",
    "exec-action",
    "run-action",
];

pub(crate) fn find_theory(command: &str, sources: &[Source], name: &str) -> Result<usize> {
    let theories = sources
        .iter()
        .enumerate()
        .filter(|(_, source)| source.kind == Kind::TheoryScript);
    let matches: Vec<_> = theories
        .clone()
        .filter(|(_, source)| source.logical == name)
        .collect();
    match matches.as_slice() {
        [(index, _)] => Ok(*index),
        [] => bail!(
            "theory not found for {command}: {name}{}",
            did_you_mean(name, theories.map(|(_, source)| source.logical.as_str())),
        ),
        _ => bail!(
            "ambiguous theory for {command}: {name} in {}",
            matches
                .into_iter()
                .map(|(_, source)| describe_source(source))
                .collect::<Vec<_>>()
                .join(", "),
        ),
    }
}

pub(crate) fn describe_source(source: &Source) -> String {
    format!(
        "{}:{} ({})",
        source.package.name, source.relative_path, source.logical
    )
}

pub(crate) struct Selection<'a> {
    pub(crate) sources: &'a [Source],
    pub(crate) package_name: &'a str,
    pub(crate) package_root: &'a Path,
    pub(crate) rules: &'a SourceSelection,
}

impl Selection<'_> {
    pub(crate) fn explicit_names(&self, targets: &[String]) -> Result<Vec<String>> {
        let mut names = Vec::new();
        for target in targets {
            if let Some(name) = target.strip_prefix('@') {
                project::group_name(target)?;
                names.extend(self.group_members(name)?);
            } else {
                names.push(self.command_line_name(target)?);
            }
        }
        Ok(names)
    }

    pub(crate) fn indices(
        &self,
        names: Vec<String>,
        first_word: Option<&str>,
    ) -> Result<Vec<usize>> {
        let mut selected = Vec::new();
        for name in names {
            let before = selected.len();
            selected.extend(
                (0..self.sources.len()).filter(|&index| self.sources[index].logical == name),
            );
            if selected.len() == before {
                bail!(self.unknown(&name, first_word));
            }
        }
        Ok(selected)
    }

    pub(crate) fn root_names(&self) -> Vec<String> {
        self.sources
            .iter()
            .filter(|source| source.package.name == self.package_name)
            .map(|source| source.logical.clone())
            .collect()
    }

    pub(crate) fn default_names(&self) -> Result<Vec<String>> {
        let selection = self.rules;
        let mut names = Vec::new();
        for root in &selection.roots {
            if let Some(name) = root.strip_prefix('@') {
                names.extend(self.group_members(name)?);
            } else {
                names.push(self.root_name(root)?);
            }
        }
        for group in &selection.root_groups {
            names.extend(self.group_members(group)?);
        }
        Ok(names)
    }

    fn group_members(&self, name: &str) -> Result<BTreeSet<String>> {
        let package = self.package_name;
        let group = self
            .rules
            .groups
            .get(name)
            .ok_or_else(|| anyhow!("unknown group: {package}:{name}"))?;
        let members: BTreeSet<_> = self
            .sources
            .iter()
            .filter(|source| source.package.name == package && group.matches(&source.relative_path))
            .map(|source| source.logical.clone())
            .collect();
        if members.is_empty() && !group.allow_empty {
            bail!("group {package}:{name} matched no sources");
        }
        Ok(members)
    }

    /// Targets are logical names unless they look like a file path, which
    /// is relative to the current directory.
    fn command_line_name(&self, token: &str) -> Result<String> {
        if [".uo", ".ui", ".dat", ".art"]
            .iter()
            .any(|ext| token.ends_with(ext))
        {
            bail!("build targets are logical names, not object files: {token}");
        }
        let source_file = Path::new(token)
            .extension()
            .is_some_and(|extension| extension == "sml" || extension == "sig");
        if !source_file && !token.contains('/') {
            return Ok(token.to_owned());
        }
        let candidates = if source_file {
            vec![token.to_owned()]
        } else {
            vec![token.to_owned(), format!("{token}.sml")]
        };
        let wanted: Vec<_> = candidates
            .iter()
            .filter_map(|candidate| fs::canonicalize(candidate).ok())
            .collect();
        let file_names: Vec<_> = candidates
            .iter()
            .filter_map(|candidate| Path::new(candidate).file_name())
            .collect();
        self.unique_name(
            |source| {
                source
                    .path
                    .file_name()
                    .is_some_and(|name| file_names.contains(&name))
                    && fs::canonicalize(&source.path).is_ok_and(|path| wanted.contains(&path))
            },
            || format!("build target path is not a known source: {token}"),
            || format!("ambiguous build target path: {token}"),
        )
    }

    /// A root is a logical name or a package-relative path, `.sml` optional.
    pub(crate) fn root_name(&self, root: &str) -> Result<String> {
        let exact = project::under(self.package_root, root);
        let mut sml = exact.clone().into_os_string();
        sml.push(".sml");
        let relative: Vec<_> = [exact, PathBuf::from(sml)]
            .into_iter()
            .filter_map(|path| {
                path.strip_prefix(self.package_root)
                    .ok()
                    .map(Path::to_path_buf)
            })
            .collect();
        let label = format!("{}:{root}", self.package_name);
        self.unique_name(
            |source| {
                source.package.name == self.package_name
                    && (source.logical == root
                        || relative
                            .iter()
                            .any(|path| path == Path::new(&source.relative_path)))
            },
            || format!("unknown build root: {label}"),
            || format!("ambiguous build root: {label}"),
        )
    }

    fn unique_name(
        &self,
        matches: impl Fn(&Source) -> bool,
        none: impl FnOnce() -> String,
        several: impl FnOnce() -> String,
    ) -> Result<String> {
        let mut names: Vec<&str> = self
            .sources
            .iter()
            .filter(|source| matches(source))
            .map(|source| source.logical.as_str())
            .collect();
        names.sort_unstable();
        names.dedup();
        match names.as_slice() {
            [] => Err(anyhow!(none())),
            [name] => Ok((*name).to_owned()),
            _ => Err(anyhow!(several())),
        }
    }

    fn unknown(&self, target: &str, first_word: Option<&str>) -> String {
        let commands: &[&str] = if first_word == Some(target) {
            &COMMANDS
        } else {
            &[]
        };
        let names = self.sources.iter().map(|source| source.logical.as_str());
        format!(
            "unknown build target: {target}{}",
            did_you_mean(target, commands.iter().copied().chain(names))
        )
    }
}

/// A line naming the candidates nearest NAME, nearest first, or nothing.
pub(crate) fn did_you_mean<'a>(name: &str, candidates: impl Iterator<Item = &'a str>) -> String {
    let limit = (name.len() / 4).max(1);
    let lower = name.to_lowercase();
    let mut near: Vec<(usize, &str)> = candidates
        .filter(|candidate| *candidate != name && candidate.len().abs_diff(name.len()) <= limit)
        .map(|candidate| {
            (
                strsim::osa_distance(&lower, &candidate.to_lowercase()),
                candidate,
            )
        })
        .filter(|(distance, _)| *distance <= limit)
        .collect();
    near.sort_unstable();
    near.dedup();
    let names: Vec<&str> = near
        .iter()
        .take(3)
        .map(|(_, candidate)| *candidate)
        .collect();
    if names.is_empty() {
        String::new()
    } else {
        format!("\ndid you mean {}?", names.join(", "))
    }
}

#[cfg(test)]
mod tests {
    use super::did_you_mean;

    #[test]
    fn suggestions_rank_by_distance_then_name() {
        assert_eq!(
            did_you_mean(
                "fooThm",
                ["fpoThm", "fooThn", "faoThm", "foxThm", "fooThm"].into_iter(),
            ),
            "\ndid you mean faoThm, fooThn, foxThm?"
        );
        assert_eq!(
            did_you_mean("abcdefgh", ["abcdefaa", "abcdefgz", "abcdxxxx"].into_iter(),),
            "\ndid you mean abcdefgz, abcdefaa?"
        );
        assert_eq!(
            did_you_mean(
                "length_append",
                ["LENGTH_APPEND", "length_appendx"].into_iter()
            ),
            "\ndid you mean LENGTH_APPEND, length_appendx?"
        );
        assert_eq!(
            did_you_mean("zzzzzz", ["build", "buildhol", "run"].into_iter()),
            ""
        );
    }

    #[test]
    fn suggestions_are_the_three_nearest_within_a_quarter_of_the_length() {
        let candidates = ["Lists", "lsit", "Lisp", "List", "Lisst", "Other"];
        assert_eq!(
            did_you_mean("List", candidates.into_iter()),
            "\ndid you mean Lisp, Lisst, Lists?"
        );
        assert_eq!(did_you_mean("Zzz", candidates.into_iter()), "");
    }
}

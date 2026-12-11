use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};

use crate::analysis::Facts;
use crate::sources::{Kind, Observation as Directory, Package as SourcePackage};

use super::super::ResolvedFact;
use super::super::inputs::{Expansion, ExpansionKey};
use super::edges::Edges;
use super::files::File;
use crate::files::{Stamp, Stamped};

pub(super) const VERSION: &str = "holbuild-plan-record-v6";

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Package {
    pub(super) name: String,
    pub(super) root: PathBuf,
}

impl Package {
    pub(super) fn of(package: &SourcePackage) -> Self {
        Self {
            name: package.name.clone(),
            root: package.root.clone(),
        }
    }
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct SourceEntry {
    pub(super) package: usize,
    pub(super) kind: Kind,
    pub(super) logical: String,
    pub(super) relative: String,
    pub(super) path: PathBuf,
}

impl SourceEntry {
    fn parse(fields: &[&str], packages: &[Package]) -> Result<Self> {
        let [package, kind, logical, relative, physical] = fields else {
            bail!("source");
        };
        let package: usize = package.parse()?;
        let root = &packages
            .get(package)
            .ok_or_else(|| anyhow::anyhow!("package index"))?
            .root;
        Ok(Self {
            package,
            kind: match *kind {
                "t" => Kind::TheoryScript,
                "m" => Kind::Sml,
                "s" => Kind::Sig,
                _ => bail!("source kind"),
            },
            logical: (*logical).to_owned(),
            relative: (*relative).to_owned(),
            path: if physical.is_empty() {
                root.join(relative)
            } else {
                PathBuf::from(physical)
            },
        })
    }

    fn render(&self, out: &mut String, packages: &[Package]) -> Result<()> {
        let package = &packages[self.package];
        let physical = if self.path == package.root.join(&self.relative) {
            ""
        } else {
            path_text(&self.path)?
        };
        line(
            out,
            'S',
            &[
                &self.package.to_string(),
                match self.kind {
                    Kind::TheoryScript => "t",
                    Kind::Sml => "m",
                    Kind::Sig => "s",
                },
                text(&self.logical)?,
                text(&self.relative)?,
                physical,
            ],
        );
        Ok(())
    }
}

#[derive(PartialEq, Eq)]
pub(in crate::plan) struct NodeEntry {
    pub(in crate::plan) hash: String,
    pub(in crate::plan) key: String,
    pub(in crate::plan) extra_key: Option<String>,
    pub(in crate::plan) config: Vec<String>,
    pub(in crate::plan) deps: Facts,
    pub(in crate::plan) edges: Vec<ResolvedFact>,
}

impl NodeEntry {
    fn parse(fields: &[&str]) -> Result<(usize, Self)> {
        let [
            source,
            hash,
            input_key,
            extra_key,
            config,
            loads,
            uses,
            extra_deps,
            extra_outputs,
            mentions,
            declared,
            external,
            resolved,
        ] = fields
        else {
            bail!("node");
        };
        let deps = Facts {
            loads: set(loads),
            uses: set(uses),
            extra_deps: set(extra_deps),
            extra_outputs: set(extra_outputs),
            mentions: set(mentions),
        };
        let edges = Edges::decode(declared, external, resolved, &deps)?;
        Ok((
            source.parse()?,
            Self {
                hash: (*hash).to_owned(),
                key: (*input_key).to_owned(),
                extra_key: (!extra_key.is_empty()).then(|| (*extra_key).to_owned()),
                config: split_items(config).map(str::to_owned).collect(),
                deps,
                edges,
            },
        ))
    }

    fn render(&self, out: &mut String, source: usize) -> Result<()> {
        let edges = Edges::encode(&self.edges, &self.deps)?;
        line(
            out,
            'N',
            &[
                &source.to_string(),
                &self.hash,
                &self.key,
                self.extra_key.as_deref().unwrap_or_default(),
                &checked_items(&self.config)?,
                &checked_items(&self.deps.loads)?,
                &checked_items(&self.deps.uses)?,
                &checked_items(&self.deps.extra_deps)?,
                &checked_items(&self.deps.extra_outputs)?,
                &checked_items(&self.deps.mentions)?,
                &edges.declared,
                &edges.external,
                &edges.resolved,
            ],
        );
        Ok(())
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct ToolchainEntry {
    pub(super) hol: Stamp,
    pub(super) state: Stamp,
    pub(super) racy: bool,
    pub(super) key: String,
}

impl ToolchainEntry {
    fn parse(text: &str) -> Result<Self> {
        let stamps = text.split('\x01').collect::<Vec<_>>();
        let [hol, state, racy, key] = stamps.as_slice() else {
            bail!("toolchain");
        };
        Ok(Self {
            hol: Stamp::parse(hol)?,
            state: Stamp::parse(state)?,
            racy: parse_bit(racy)?,
            key: (*key).to_owned(),
        })
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct Member {
    pub(super) path: PathBuf,
    pub(super) kind: MemberKind,
}

#[derive(PartialEq, Eq)]
pub(super) enum MemberKind {
    Directory,
    File,
    Missing,
}

impl MemberKind {
    fn parse(text: &str) -> Result<Self> {
        match text {
            "d" => Ok(Self::Directory),
            "f" => Ok(Self::File),
            "n" => Ok(Self::Missing),
            _ => bail!("package member kind"),
        }
    }

    fn token(&self) -> &'static str {
        match self {
            Self::Directory => "d",
            Self::File => "f",
            Self::Missing => "n",
        }
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct Record {
    pub(super) fingerprint: String,
    pub(super) toolchain: ToolchainEntry,
    pub(super) action_key: String,
    pub(super) targets: Vec<String>,
    pub(super) roots: Vec<usize>,
    pub(super) packages: Vec<Package>,
    pub(super) members: Vec<Member>,
    pub(super) sources: Vec<SourceEntry>,
    pub(super) dirs: BTreeMap<PathBuf, Directory>,
    pub(super) input_dirs: BTreeMap<PathBuf, Stamped>,
    pub(super) expansions: BTreeMap<ExpansionKey, Expansion>,
    pub(super) files: BTreeMap<PathBuf, File>,
    pub(super) generator_files: BTreeSet<PathBuf>,
    pub(super) nodes: BTreeMap<usize, NodeEntry>,
}

impl Record {
    pub(super) fn read(body: &str) -> Result<Self> {
        let mut lines = body.split('\n').filter(|row| !row.is_empty());
        let Some(version) = lines.next() else {
            bail!("truncated");
        };
        if version != VERSION {
            bail!("format {version}");
        }
        let fingerprint = header(lines.next(), 'F')?.to_owned();
        let toolchain = ToolchainEntry::parse(header(lines.next(), 'T')?)?;
        let action_key = header(lines.next(), 'A')?.to_owned();
        let targets = split_items(header(lines.next(), 'G')?)
            .map(str::to_owned)
            .collect();
        let roots = split_items(header(lines.next(), 'R')?)
            .map(str::parse)
            .collect::<Result<_, _>>()?;
        let mut record = Self {
            fingerprint,
            toolchain,
            action_key,
            targets,
            roots,
            packages: Vec::new(),
            members: Vec::new(),
            sources: Vec::new(),
            dirs: BTreeMap::new(),
            input_dirs: BTreeMap::new(),
            expansions: BTreeMap::new(),
            files: BTreeMap::new(),
            generator_files: BTreeSet::new(),
            nodes: BTreeMap::new(),
        };
        for row in lines.by_ref() {
            if row == "E" {
                if lines.next().is_some() {
                    bail!("text after the end marker");
                }
                record.check_indices()?;
                return Ok(record);
            }
            record.entry(row)?;
        }
        bail!("truncated")
    }

    fn check_indices(&self) -> Result<()> {
        let selected = &self.nodes;
        if self.roots.iter().any(|root| !selected.contains_key(root))
            || selected.iter().any(|(index, node)| {
                *index >= self.sources.len()
                    || node
                        .edges
                        .iter()
                        .flat_map(ResolvedFact::nodes)
                        .any(|target| !selected.contains_key(&target))
            })
        {
            bail!("node index");
        }
        Ok(())
    }

    fn entry(&mut self, row: &str) -> Result<()> {
        let (tag, body) = row.split_at(row.chars().next().map_or(0, char::len_utf8));
        let fields = body.split('\x01').collect::<Vec<_>>();
        match (tag, fields.as_slice()) {
            ("P", [name, root]) => self.packages.push(Package {
                name: (*name).to_owned(),
                root: PathBuf::from(root),
            }),
            ("S", fields) => self
                .sources
                .push(SourceEntry::parse(fields, &self.packages)?),
            ("N", fields) => {
                let (index, node) = NodeEntry::parse(fields)?;
                if self.nodes.insert(index, node).is_some() {
                    bail!("duplicate node");
                }
            }
            ("f", [path, stamp, racy, hash]) => {
                self.files.insert(
                    PathBuf::from(path),
                    File {
                        stamp: Stamp::parse(stamp)?,
                        racy: parse_bit(racy)?,
                        hash: (*hash).to_owned(),
                    },
                );
            }
            ("g", [path]) => {
                self.generator_files.insert(PathBuf::from(path));
            }
            ("D", [path, stamp, racy, entries]) => {
                self.dirs.insert(
                    PathBuf::from(path),
                    Directory {
                        stat: Stamped {
                            stamp: Stamp::parse(stamp)?,
                            racy: parse_bit(racy)?,
                        },
                        entries: split_items(entries).map(str::to_owned).collect(),
                    },
                );
            }
            ("d", [path, stamp, racy]) => {
                self.input_dirs.insert(
                    PathBuf::from(path),
                    Stamped {
                        stamp: Stamp::parse(stamp)?,
                        racy: parse_bit(racy)?,
                    },
                );
            }
            ("X", [package, base, declaration, files, dirs]) => {
                let key = ExpansionKey {
                    package: (*package).to_owned(),
                    base: PathBuf::from(base),
                    declaration: (*declaration).to_owned(),
                };
                let files = split_items(files)
                    .map(|file| {
                        let (rel, abs) = file
                            .split_once('\x03')
                            .ok_or_else(|| anyhow::anyhow!("expanded input"))?;
                        Ok((rel.to_owned(), PathBuf::from(abs)))
                    })
                    .collect::<Result<_>>()?;
                let observed = split_items(dirs).map(PathBuf::from).collect();
                self.expansions.insert(key, Expansion { files, observed });
            }
            ("M", [path, kind]) => self.members.push(Member {
                path: PathBuf::from(path),
                kind: MemberKind::parse(kind)?,
            }),
            _ => bail!("entry {tag}"),
        }
        Ok(())
    }

    pub(super) fn render(&self) -> Result<String> {
        let mut body = format!("{VERSION}\n");
        line(&mut body, 'F', &[&self.fingerprint]);
        let toolchain = &self.toolchain;
        line(
            &mut body,
            'T',
            &[
                &toolchain.hol.render(),
                &toolchain.state.render(),
                bit(toolchain.racy),
                &toolchain.key,
            ],
        );
        line(&mut body, 'A', &[&self.action_key]);
        line(&mut body, 'G', &[&checked_items(&self.targets)?]);
        line(
            &mut body,
            'R',
            &[&items(self.roots.iter().map(usize::to_string))],
        );
        for package in &self.packages {
            line(
                &mut body,
                'P',
                &[text(&package.name)?, path_text(&package.root)?],
            );
        }
        for member in &self.members {
            line(
                &mut body,
                'M',
                &[path_text(&member.path)?, member.kind.token()],
            );
        }
        for (path, dir) in &self.dirs {
            line(
                &mut body,
                'D',
                &[
                    path_text(path)?,
                    &dir.stat.stamp.render(),
                    bit(dir.stat.racy),
                    &checked_items(&dir.entries)?,
                ],
            );
        }
        for (path, file) in &self.files {
            line(
                &mut body,
                'f',
                &[
                    path_text(path)?,
                    &file.stamp.render(),
                    bit(file.racy),
                    &file.hash,
                ],
            );
        }
        for path in &self.generator_files {
            line(&mut body, 'g', &[path_text(path)?]);
        }
        for (path, dir) in &self.input_dirs {
            line(
                &mut body,
                'd',
                &[path_text(path)?, &dir.stamp.render(), bit(dir.racy)],
            );
        }
        self.render_expansions(&mut body)?;
        for source in &self.sources {
            source.render(&mut body, &self.packages)?;
        }
        for (&index, node) in &self.nodes {
            node.render(&mut body, index)?;
        }
        body.push_str("E\n");
        Ok(body)
    }

    fn render_expansions(&self, body: &mut String) -> Result<()> {
        for (key, expansion) in &self.expansions {
            let files = expansion
                .files
                .iter()
                .map(|(rel, abs)| Ok(format!("{}\x03{}", text(rel)?, path_text(abs)?)))
                .collect::<Result<Vec<_>>>()?;
            let dirs = expansion
                .observed
                .iter()
                .map(|path| path_text(path))
                .collect::<Result<Vec<_>>>()?;
            line(
                body,
                'X',
                &[
                    text(&key.package)?,
                    path_text(&key.base)?,
                    text(&key.declaration)?,
                    &items(files),
                    &items(dirs),
                ],
            );
        }
        Ok(())
    }
}

fn header(row: Option<&str>, tag: char) -> Result<&str> {
    row.and_then(|row| row.strip_prefix(tag))
        .ok_or_else(|| anyhow::anyhow!("missing {tag}"))
}

fn line(out: &mut String, tag: char, fields: &[&str]) {
    writeln!(out, "{tag}{}", fields.join("\x01")).ok();
}

pub(super) fn items(values: impl IntoIterator<Item = impl AsRef<str>>) -> String {
    values
        .into_iter()
        .map(|value| value.as_ref().to_owned())
        .collect::<Vec<_>>()
        .join("\x02")
}

pub(super) fn split_items(value: &str) -> impl Iterator<Item = &str> {
    value.split_terminator('\x02')
}

fn checked_items<'a>(values: impl IntoIterator<Item = &'a String>) -> Result<String> {
    let values = values
        .into_iter()
        .map(|value| text(value))
        .collect::<Result<Vec<_>>>()?;
    Ok(items(values))
}

fn set(value: &str) -> BTreeSet<String> {
    split_items(value).map(str::to_owned).collect()
}

fn bit(value: bool) -> &'static str {
    if value { "1" } else { "0" }
}

fn parse_bit(value: &str) -> Result<bool> {
    match value {
        "0" => Ok(false),
        "1" => Ok(true),
        _ => bail!("expected 0 or 1, found {value}"),
    }
}

fn path_text(path: &Path) -> Result<&str> {
    text(
        path.to_str()
            .ok_or_else(|| anyhow::anyhow!("a path is not UTF-8: {}", path.display()))?,
    )
}

pub(super) fn text(value: &str) -> Result<&str> {
    if value.contains(['\n', '\x01', '\x02', '\x03']) {
        bail!("a path or name holds a control character: {value:?}");
    }
    Ok(value)
}

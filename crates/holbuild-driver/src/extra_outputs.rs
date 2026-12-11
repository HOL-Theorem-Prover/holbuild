use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::sha256_hex;

use crate::analysis::{escape, unescape};
use crate::files::{copy_atomic, read_optional, remove_if_present, write_atomic};
use crate::kv;
use crate::plan::Node;
use crate::project::under;
use crate::sources::{Kind, Source};

const OWNER: &str = "holbuild-extra-output-owner-v1";
const ACTION: &str = "holbuild-extra-output-action-v1";

pub(crate) fn paths<'a>(node: &'a Node<'_>) -> impl Iterator<Item = PathBuf> + 'a {
    let source = node.source;
    let dir = if source.package.is_project_root {
        source
            .path
            .parent()
            .unwrap_or(&source.package.root)
            .to_path_buf()
    } else {
        source
            .package
            .obj_dir
            .with_file_name("extra-outputs")
            .join(source.relative_dir())
    };
    node.extra_outputs
        .iter()
        .map(move |output| under(&dir, output))
}

pub(crate) fn validate_owners(nodes: &[Node<'_>]) -> Result<()> {
    let mut owners = BTreeMap::new();
    for node in nodes {
        for (declaration, path) in node.extra_outputs.iter().zip(paths(node)) {
            validate_declaration(node.source, declaration)?;
            if path.is_dir() {
                bail!(
                    "holbuild_extra_outputs path is a directory: {}",
                    path.display()
                );
            }
            if let Some(previous) = owners.insert(path.clone(), node.source)
                && !std::ptr::eq(previous, node.source)
            {
                bail!(
                    "extra output has multiple owners: {} ({} and {})",
                    path.display(),
                    previous.logical,
                    node.source.logical,
                );
            }
        }
    }
    Ok(())
}

pub(crate) fn declarations(source: &Source) -> impl Iterator<Item = PathBuf> {
    read_declarations(&source.path)
        .into_iter()
        .flatten()
        .map(|path| under(Path::new(source.relative_dir()), &path))
}

pub(crate) fn read_declarations(path: &Path) -> io::Result<Vec<String>> {
    let text = fs::read_to_string(path)?;
    Ok(crate::source_directives::extra_outputs(&text)
        .into_iter()
        .filter(|path| declaration_problem(path).is_none())
        .collect())
}

fn declaration_problem(declaration: &str) -> Option<&'static str> {
    let components = declaration.split(['/', '\\']);
    if declaration.is_empty() {
        Some("contains an empty path")
    } else if Path::new(declaration).is_absolute() {
        Some("path must be relative to the declaring source")
    } else if components.clone().any(|part| matches!(part, "." | "..")) {
        Some("path must not contain . or .. components")
    } else if declaration.ends_with(['/', '\\']) {
        Some("path must name a file, not a directory")
    } else if declaration.contains(['*', '?', '[', ']']) {
        Some("path must be a fixed file path, not a glob")
    } else {
        None
    }
}

fn validate_declaration(source: &Source, declaration: &str) -> Result<()> {
    let file = source.path.display();
    if let Some(problem) = declaration_problem(declaration) {
        bail!("holbuild_extra_outputs in {file} {problem}: {declaration}");
    }
    if source.kind != Kind::TheoryScript {
        bail!("holbuild_extra_outputs in {file} is only supported for theory-script actions");
    }
    Ok(())
}

pub(crate) fn clear_package(holbuild: &Path, package: &str) -> Result<()> {
    let root = holbuild.join("extra-outputs");
    for subdir in ["owners", "actions"] {
        let dir = root.join(subdir);
        let entries = match fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        for entry in entries {
            let path = entry?.path();
            if let Some(text) = read_optional(&path)?
                && text
                    .lines()
                    .nth(1)
                    .and_then(Owner::parse)
                    .is_some_and(|owner| owner.package == package)
            {
                remove_if_present(&path)?;
            }
        }
    }
    Ok(())
}

pub(crate) struct Registry<'a> {
    root: PathBuf,
    source: &'a Source,
}

impl<'a> Registry<'a> {
    pub(crate) fn new(holbuild: &Path, source: &'a Source) -> Self {
        Self {
            root: holbuild.join("extra-outputs"),
            source,
        }
    }

    pub(crate) fn claim(&self, node: &Node<'_>) -> Result<()> {
        let missing = paths(node)
            .collect::<BTreeSet<_>>()
            .into_iter()
            .filter_map(|path| match self.owner(&path) {
                Ok(Some(owner)) if owner.matches(self.source) => None,
                Ok(Some(owner)) => Some(Err(anyhow::anyhow!(
                    "extra output is already owned: {} by {}",
                    path.display(),
                    owner.label()
                ))),
                Ok(None) => Some(Ok(path)),
                Err(error) => Some(Err(error)),
            })
            .collect::<Result<Vec<_>>>()?;
        let mut created: Vec<PathBuf> = Vec::new();
        for path in missing {
            let claim = self.owner_path(&path);
            let record = kv::render(&[OWNER.to_owned(), self.owner_line(), path_line(&path)]);
            if let Err(error) = write_atomic(&claim, &record) {
                for claim in created {
                    let _ = remove_if_present(&claim);
                }
                return Err(error.into());
            }
            created.push(claim);
        }
        Ok(())
    }

    pub(crate) fn install(&self, node: &Node<'_>, stage: &Path) -> Result<()> {
        for declaration in &node.extra_outputs {
            let staged = stage.join(declaration);
            if staged.is_dir() {
                bail!("declared extra output is not a file: {declaration}");
            }
            if !staged.is_file() {
                bail!(
                    "theory {} did not produce declared extra output: {declaration}",
                    self.source.logical,
                );
            }
        }
        for (declaration, path) in node.extra_outputs.iter().zip(paths(node)) {
            copy_atomic(&stage.join(declaration), &path)?;
        }
        self.record_install(node)
    }

    pub(crate) fn record_install(&self, node: &Node<'_>) -> Result<()> {
        self.record(&paths(node).collect())
    }

    pub(crate) fn clean(&self) -> Result<()> {
        self.record(&BTreeSet::new())
    }

    fn record(&self, outputs: &BTreeSet<PathBuf>) -> Result<()> {
        let file = self.root.join("actions").join(format!(
            "{}.outputs",
            sha256_hex(format!(
                "{}\0{}",
                self.source.package.name, self.source.relative_path
            ))
        ));
        let obsolete = self
            .recorded(&file)?
            .into_iter()
            .filter(|path| !outputs.contains(path));
        for path in obsolete {
            let owner = self.owner(&path)?;
            if let Some(owner) = owner {
                if !owner.matches(self.source) {
                    bail!(
                        "refusing to remove extra output owned by {}: {}",
                        owner.label(),
                        path.display()
                    );
                }
                remove_if_present(&path)?;
                remove_if_present(&self.owner_path(&path))?;
            } else if path.exists() {
                bail!(
                    "extra output has no ownership record; refusing to remove: {}",
                    path.display()
                );
            }
        }
        if outputs.is_empty() {
            remove_if_present(&file)?;
        } else {
            let lines = [ACTION.to_owned(), self.owner_line()]
                .into_iter()
                .chain(outputs.iter().map(|path| path_line(path)))
                .collect::<Vec<_>>();
            write_atomic(&file, &kv::render(&lines))?;
        }
        Ok(())
    }

    fn recorded(&self, file: &Path) -> Result<Vec<PathBuf>> {
        let Some(text) = read_optional(file)? else {
            return Ok(Vec::new());
        };
        let mut lines = text.lines();
        if lines.next() != Some(ACTION) {
            bail!("invalid extra-output action record: {}", file.display());
        }
        let Some(owner) = lines.next().and_then(Owner::parse) else {
            bail!("invalid extra-output action record: {}", file.display());
        };
        if !owner.matches(self.source) {
            bail!(
                "extra-output action record owner mismatch: {}",
                file.display()
            );
        }
        let paths = lines
            .map(|line| {
                parse_path(line).ok_or_else(|| {
                    anyhow::anyhow!("invalid extra-output action record: {}", file.display())
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let dependency = self
            .source
            .package
            .obj_dir
            .with_file_name("extra-outputs")
            .join(self.source.relative_dir());
        Ok(paths
            .into_iter()
            .filter(|path| self.source.package.is_project_root || path.starts_with(&dependency))
            .collect())
    }

    fn owner_line(&self) -> String {
        format!(
            "owner {} {} {}",
            escape(&self.source.package.name),
            escape(&self.source.relative_path),
            escape(&self.source.logical),
        )
    }

    fn owner_path(&self, output: &Path) -> PathBuf {
        self.root.join("owners").join(format!(
            "{}.owner",
            sha256_hex(output.to_string_lossy().as_bytes())
        ))
    }

    fn owner(&self, output: &Path) -> Result<Option<Owner>> {
        let file = self.owner_path(output);
        let Some(text) = read_optional(&file)? else {
            return Ok(None);
        };
        let lines = text.lines().collect::<Vec<_>>();
        let [OWNER, owner, path] = lines.as_slice() else {
            bail!("invalid extra-output ownership record: {}", file.display());
        };
        let (Some(owner), Some(path)) = (Owner::parse(owner), parse_path(path)) else {
            bail!("invalid extra-output ownership record: {}", file.display());
        };
        if path != output {
            bail!(
                "extra-output ownership record path mismatch: {}",
                file.display()
            );
        }
        Ok(Some(owner))
    }
}

struct Owner {
    package: String,
    source: String,
    logical: String,
}

impl Owner {
    fn parse(line: &str) -> Option<Self> {
        let fields = line.split(' ').collect::<Vec<_>>();
        let ["owner", package, source, logical] = fields.as_slice() else {
            return None;
        };
        Some(Self {
            package: unescape(package),
            source: unescape(source),
            logical: unescape(logical),
        })
    }

    fn matches(&self, source: &Source) -> bool {
        self.package == source.package.name && self.source == source.relative_path
    }

    fn label(&self) -> String {
        format!("{}:{} ({})", self.package, self.logical, self.source)
    }
}

fn path_line(path: &Path) -> String {
    format!("path {}", escape(&path.to_string_lossy()))
}

fn parse_path(line: &str) -> Option<PathBuf> {
    let encoded = line.strip_prefix("path ")?;
    (!encoded.contains(' ')).then(|| PathBuf::from(unescape(encoded)))
}

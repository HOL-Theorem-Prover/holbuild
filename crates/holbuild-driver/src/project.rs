use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result, anyhow, bail};
use holbuild_core::ReleaseVersion;
use serde::Deserialize;

const MANIFEST_NAMES: [&str; 2] = ["holbuild.toml", "holproject.toml"];
const SUPPORTED_SCHEMA: i64 = 2;

/// The project a build runs in: its manifest, where it is, and where its
/// `.holbuild` directory goes.
pub(crate) struct Project {
    pub(crate) root: PathBuf,
    pub(crate) artifact_root: PathBuf,
    pub(crate) name: String,
    pub(crate) build: Build,
    pub(crate) hol: HolDependency,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    holbuild: Option<HolbuildTable>,
    project: ProjectTable,
    #[serde(default)]
    build: Build,
    #[serde(default)]
    dependencies: BTreeMap<String, HolDependency>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HolbuildTable {
    schema: Option<i64>,
    minimum_version: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ProjectTable {
    name: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Build {
    #[serde(default = "default_members")]
    pub(crate) members: Vec<String>,
    #[serde(default)]
    pub(crate) exclude: Vec<String>,
    #[serde(default)]
    pub(crate) exclude_globs: Vec<String>,
    #[serde(default)]
    pub(crate) roots: Vec<String>,
}

impl Default for Build {
    fn default() -> Self {
        Self {
            members: default_members(),
            exclude: Vec::new(),
            exclude_globs: Vec::new(),
            roots: Vec::new(),
        }
    }
}

fn default_members() -> Vec<String> {
    vec![".".to_owned()]
}

/// The HOL sources a project builds against.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct HolDependency {
    pub(crate) git: String,
    pub(crate) rev: String,
}

impl Project {
    /// Finds the manifest in the start directory or its parents.
    pub(crate) fn discover(source_dir: Option<PathBuf>) -> Result<Self> {
        let cwd = env::current_dir().context("cannot read the current directory")?;
        let chosen = source_dir.or_else(|| env::var_os("HOLBUILD_SOURCE_DIR").map(PathBuf::from));
        let start_dir = chosen.as_deref().unwrap_or(&cwd);
        let start = fs::canonicalize(start_dir)
            .with_context(|| format!("cannot open source directory {}", start_dir.display()))?;
        let manifest = start
            .ancestors()
            .find_map(manifest_in)
            .ok_or_else(|| anyhow!("no holbuild.toml or holproject.toml found in --source-dir/current directory or parents"))?;
        let root = manifest
            .parent()
            .map_or_else(PathBuf::new, Path::to_path_buf);
        let artifact_root = if chosen.is_some() { cwd } else { root.clone() };
        Self::load(&manifest, root, artifact_root).with_context(|| manifest.display().to_string())
    }

    fn load(manifest: &Path, root: PathBuf, artifact_root: PathBuf) -> Result<Self> {
        let text = fs::read_to_string(manifest).context("cannot read manifest")?;
        let Manifest {
            holbuild,
            project,
            build,
            mut dependencies,
        } = toml::from_str(&text)?;
        if let Some(table) = holbuild {
            table.check()?;
        }
        check_safe_name(&project.name)?;
        for (field, paths) in [
            ("build.members", &build.members),
            ("build.exclude", &build.exclude),
        ] {
            check_relative(field, paths)?;
        }
        let hol = dependencies
            .remove("hol")
            .ok_or_else(|| anyhow!("manifest must declare [dependencies.hol]"))?;
        if let Some(name) = dependencies.keys().next() {
            bail!("dependencies.{name}: package dependencies are not supported by this build yet");
        }
        hol.check()?;
        Ok(Self {
            root,
            artifact_root,
            name: project.name,
            build,
            hol,
        })
    }

    pub(crate) fn holbuild_dir(&self) -> PathBuf {
        self.artifact_root.join(".holbuild")
    }
}

fn manifest_in(dir: &Path) -> Option<PathBuf> {
    MANIFEST_NAMES
        .iter()
        .map(|name| dir.join(name))
        .find(|path| path.symlink_metadata().is_ok())
}

/// Whether DIR holds a package manifest of its own.
pub(crate) fn has_manifest(dir: &Path) -> bool {
    manifest_in(dir).is_some()
}

impl HolbuildTable {
    fn check(&self) -> Result<()> {
        if self.schema.is_some_and(|schema| schema != SUPPORTED_SCHEMA) {
            bail!("only legacy manifest schema 2 is supported");
        }
        let Some(text) = &self.minimum_version else {
            return Ok(());
        };
        if text.is_empty() {
            bail!("holbuild.minimum_version must not be empty");
        }
        let required: ReleaseVersion = text
            .parse()
            .map_err(|error| anyhow!("invalid holbuild.minimum_version: {error}"))?;
        let current = ReleaseVersion::CURRENT;
        if current < required {
            bail!(
                "invalid holbuild.minimum_version: project requires holbuild >= {required}, but this is holbuild {current}"
            );
        }
        Ok(())
    }
}

impl HolDependency {
    fn check(&self) -> Result<()> {
        let full_commit = self.rev.len() == 40
            && self
                .rev
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'));
        if !full_commit {
            bail!(
                "git dependency rev must be a full 40-character lowercase hex commit: {}",
                self.rev
            );
        }
        Ok(())
    }
}

fn check_safe_name(name: &str) -> Result<()> {
    if name.is_empty() {
        bail!("project.name must not be empty");
    }
    let safe = name
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-'));
    if !safe || name == "." || name == ".." {
        bail!("project.name must be a safe dependency name: {name}");
    }
    Ok(())
}

fn check_relative(field: &str, paths: &[String]) -> Result<()> {
    for path in paths {
        let relative = Path::new(path)
            .components()
            .all(|part| matches!(part, Component::Normal(_) | Component::CurDir));
        if !relative {
            bail!("{field} must be package-root-relative: {path}");
        }
    }
    Ok(())
}

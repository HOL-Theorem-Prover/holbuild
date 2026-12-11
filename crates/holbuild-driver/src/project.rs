use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::num::NonZeroUsize;
use std::path::{Path, PathBuf};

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
    pub(crate) sources: SourceSelection,
    pub(crate) hol: HolDependency,
    /// The local configuration's job count.
    pub(crate) jobs: Option<NonZeroUsize>,
}

/// Which files of the package are its sources, and which it builds by default.
pub(crate) struct SourceSelection {
    pub(crate) members: Vec<String>,
    /// Package-relative paths, each excluding itself and what is under it.
    pub(crate) excludes: Vec<String>,
    /// Patterns over package-relative paths; `*` matches across `/`.
    pub(crate) exclude_globs: Vec<String>,
    pub(crate) roots: Vec<String>,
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
    #[serde(rename = "run")]
    _run: Option<crate::project_inputs::RunInputs>,
    #[serde(rename = "heap")]
    _heap: Option<Vec<crate::project_inputs::Image>>,
    #[serde(rename = "executable")]
    _executable: Option<Vec<crate::project_inputs::Image>>,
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
struct Build {
    #[serde(default = "default_members")]
    members: Vec<String>,
    #[serde(default)]
    exclude: Vec<String>,
    #[serde(default)]
    exclude_globs: Vec<String>,
    #[serde(default)]
    roots: Vec<String>,
}

/// `.holconfig.toml`: this checkout's own settings, never a package's.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct LocalConfig {
    #[serde(default)]
    build: LocalBuild,
    overrides: Option<toml::Table>,
    remote_cache: Option<toml::Table>,
    gc: Option<toml::Table>,
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct LocalBuild {
    #[serde(default)]
    exclude: Vec<String>,
    #[serde(default)]
    exclude_globs: Vec<String>,
    jobs: Option<NonZeroUsize>,
    tactic_timeout: Option<toml::Value>,
    checkpoint_limit_gb: Option<toml::Value>,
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
        let start = std::path::absolute(chosen.as_deref().unwrap_or(&cwd))?;
        let manifest = start
            .ancestors()
            .find_map(manifest_in)
            .ok_or_else(|| anyhow!("no holbuild.toml or holproject.toml found in --source-dir/current directory or parents"))?;
        let root = manifest
            .parent()
            .map_or_else(PathBuf::new, Path::to_path_buf);
        let artifact_root = if chosen.is_some() { cwd } else { root.clone() };
        let local = LocalConfig::read(&root)?;
        let project = Self::load(&manifest, root, artifact_root, local)
            .with_context(|| manifest.display().to_string())?;
        if project.name == "hol" {
            bail!("conflicting package identity for name hol");
        }
        Ok(project)
    }

    fn load(
        manifest: &Path,
        root: PathBuf,
        artifact_root: PathBuf,
        local: LocalConfig,
    ) -> Result<Self> {
        let text = fs::read_to_string(manifest).context("cannot read manifest")?;
        let Manifest {
            holbuild,
            project,
            build,
            mut dependencies,
            _run: _,
            _heap: _,
            _executable: _,
        } = toml::from_str(&text)?;
        if let Some(table) = holbuild {
            table.check()?;
        }
        check_safe_name(&project.name)?;
        let sources = SourceSelection::new(build, local.build.exclude, local.build.exclude_globs)?;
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
            sources,
            hol,
            jobs: local.build.jobs,
        })
    }

    pub(crate) fn holbuild_dir(&self) -> PathBuf {
        self.artifact_root.join(".holbuild")
    }
}

impl LocalConfig {
    fn read(root: &Path) -> Result<Self> {
        let path = root.join(".holconfig.toml");
        let Ok(text) = fs::read_to_string(&path) else {
            return Ok(Self::default());
        };
        let config: Self = toml::from_str(&text).with_context(|| path.display().to_string())?;
        let unsupported = [
            ("overrides", config.overrides.is_some()),
            ("remote_cache", config.remote_cache.is_some()),
            ("gc", config.gc.is_some()),
            (
                "build.tactic_timeout",
                config.build.tactic_timeout.is_some(),
            ),
            (
                "build.checkpoint_limit_gb",
                config.build.checkpoint_limit_gb.is_some(),
            ),
        ];
        if let Some((field, _)) = unsupported.iter().find(|(_, set)| *set) {
            bail!(".holconfig.toml {field}: not supported by this build yet");
        }
        Ok(config)
    }
}

impl SourceSelection {
    fn new(build: Build, local_excludes: Vec<String>, local_globs: Vec<String>) -> Result<Self> {
        let members = package_relative_paths("build.members", build.members)?;
        let (mut excludes, mut exclude_globs) = split_excludes("build.exclude", build.exclude)?;
        exclude_globs.extend(package_relative_paths(
            "build.exclude_globs",
            build.exclude_globs,
        )?);
        for root in &build.roots {
            if root.starts_with('@') {
                bail!("build.roots: group roots are not supported by this build yet: {root}");
            }
            package_relative("build.roots", root)?;
        }
        let (local, local_deprecated) =
            split_excludes(".holconfig.toml build.exclude", local_excludes)?;
        excludes.extend(local);
        exclude_globs.extend(local_deprecated);
        exclude_globs.extend(package_relative_paths(
            ".holconfig.toml build.exclude_globs",
            local_globs,
        )?);
        Ok(Self {
            members,
            excludes,
            exclude_globs,
            roots: build.roots,
        })
    }
}

/// Splits exclude entries into paths and the patterns written there before
/// `exclude_globs` existed, warning once about the latter.
fn split_excludes(field: &str, entries: Vec<String>) -> Result<(Vec<String>, Vec<String>)> {
    let (mut paths, mut globs) = (Vec::new(), Vec::new());
    for entry in entries {
        if entry.contains(['*', '?']) {
            package_relative(field, &entry)?;
            if globs.is_empty() {
                eprintln!(
                    "holbuild: warning: {field} glob pattern \"{entry}\" is deprecated; use {field}_globs instead"
                );
            }
            globs.push(entry);
        } else {
            concrete_package_relative(field, &entry)?;
            paths.push(entry);
        }
    }
    Ok((paths, globs))
}

fn package_relative_paths(field: &str, paths: Vec<String>) -> Result<Vec<String>> {
    for path in &paths {
        package_relative(field, path)?;
    }
    Ok(paths)
}

fn components(path: &str) -> impl Iterator<Item = &str> {
    path.split(['/', '\\']).filter(|part| !part.is_empty())
}

fn package_relative(field: &str, path: &str) -> Result<()> {
    if Path::new(path).is_absolute() || components(path).any(|part| part == "..") {
        bail!("{field} must be package-root-relative: {path}");
    }
    Ok(())
}

/// A package-relative path compared by string equality, so spelled one way.
fn concrete_package_relative(field: &str, path: &str) -> Result<()> {
    package_relative(field, path)?;
    if path.is_empty() {
        bail!("{field} must not be empty");
    }
    if path.ends_with(['/', '\\']) {
        bail!("{field} must not have a trailing slash: {path}");
    }
    if components(path).any(|part| part == ".") {
        bail!("{field} must not contain . components: {path}");
    }
    Ok(())
}

/// PATH under ROOT, where `.` names ROOT itself.
pub(crate) fn under(root: &Path, path: &str) -> PathBuf {
    if path == "." {
        root.to_path_buf()
    } else {
        root.join(path)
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

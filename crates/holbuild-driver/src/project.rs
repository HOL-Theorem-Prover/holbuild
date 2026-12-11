mod actions;
mod dependency;
mod description;
mod generators;
mod git;
mod graph;
mod snapshot;
mod tactic_timeouts;

use std::cell::Cell;
use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::num::NonZeroUsize;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, anyhow, bail};
use holbuild_core::ReleaseVersion;
use indexmap::IndexMap;
use serde::Deserialize;

use crate::cache_config::{GcConfig, RemoteConfig};
use crate::sources::{self, Package, Source};

pub(crate) use actions::ActionRules;
pub(crate) use dependency::GitDependency;
use dependency::{Dependency, DependencyFields, Override, OverrideFields};
pub(crate) use generators::{GeneratorDiagnostics, GeneratorFailure, GeneratorUse, Generators};
pub(crate) use git::{configure_offline, display_git, offline, require_online};
pub(crate) use graph::{Graph, Inventory};
pub(crate) use snapshot::PackageSnapshot;
pub(crate) use tactic_timeouts::TacticTimeouts;

pub(crate) const MANIFEST_NAMES: [&str; 2] = ["holbuild.toml", "holproject.toml"];
const SUPPORTED_SCHEMA: i64 = 2;

thread_local! {
    static MANIFEST_PARSES: Cell<usize> = const { Cell::new(0) };
}

/// The project a build runs in: its manifest, where it is, and where its
/// `.holbuild` directory goes.
pub(crate) struct Project {
    pub(crate) root: PathBuf,
    manifest: PathBuf,
    pub(crate) artifact_root: PathBuf,
    pub(crate) name: String,
    version: Option<String>,
    pub(crate) sources: SourceSelection,
    dependencies: IndexMap<String, Dependency>,
    overrides: IndexMap<String, Override>,
    runtime: description::Runtime,
    definition_ids: description::DefinitionIds,
    theory_tactic_timeouts: BTreeMap<String, f64>,
    tactic_timeout: Option<f64>,
    actions: Arc<BTreeMap<String, ActionRules>>,
    generators: Arc<Generators>,
    /// The local configuration's job count.
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) remote_cache: RemoteConfig,
    pub(crate) gc: GcConfig,
    pub(crate) checkpoint_limit_gb: u64,
}

/// Which files of the package are its sources, and which it builds by default.
#[derive(Clone)]
pub(crate) struct SourceSelection {
    pub(crate) members: Vec<String>,
    /// Package-relative paths, each excluding itself and what is under it.
    pub(crate) excludes: Vec<String>,
    /// Patterns over package-relative paths; `*` matches across `/`.
    pub(crate) exclude_globs: Vec<String>,
    pub(crate) roots: Vec<String>,
    pub(crate) root_groups: Vec<String>,
    pub(crate) groups: BTreeMap<String, Group>,
    root_tactic_timeouts: BTreeMap<String, Option<f64>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    holbuild: Option<HolbuildTable>,
    project: ProjectTable,
    #[serde(default)]
    run: description::Run,
    #[serde(default)]
    heap: Vec<description::Image>,
    #[serde(default)]
    executable: Vec<description::Executable>,
    #[serde(default)]
    build: Build,
    #[serde(default)]
    dependencies: IndexMap<String, DependencyFields>,
    #[serde(default)]
    actions: BTreeMap<String, actions::Declaration>,
    #[serde(default)]
    generate: Vec<generators::Declaration>,
    #[serde(default)]
    generate_templates: BTreeMap<String, generators::Template>,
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
    version: Option<String>,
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
    #[serde(default)]
    root_groups: Vec<String>,
    #[serde(default)]
    groups: BTreeMap<String, Group>,
    #[serde(default)]
    root_tactic_timeouts: BTreeMap<String, f64>,
    #[serde(default)]
    theory_tactic_timeouts: BTreeMap<String, f64>,
    tactic_timeout: Option<f64>,
    #[serde(default)]
    #[serde(rename = "install_dependencies_first")]
    _install_dependencies_first: bool,
}

#[derive(Clone, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Group {
    include: Vec<String>,
    include_globs: Vec<String>,
    exclude: Vec<String>,
    exclude_globs: Vec<String>,
    pub(crate) allow_empty: bool,
}

/// `.holconfig.toml`: this checkout's own settings, never a package's.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct LocalConfig {
    #[serde(default)]
    build: LocalBuild,
    #[serde(default)]
    overrides: IndexMap<String, OverrideFields>,
    #[serde(default)]
    remote_cache: RemoteConfig,
    #[serde(default)]
    gc: GcConfig,
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct LocalBuild {
    #[serde(default)]
    exclude: Vec<String>,
    #[serde(default)]
    exclude_globs: Vec<String>,
    jobs: Option<i64>,
    tactic_timeout: Option<f64>,
    checkpoint_limit_gb: Option<i64>,
}

impl Default for Build {
    fn default() -> Self {
        Self {
            members: default_members(),
            exclude: Vec::new(),
            exclude_globs: Vec::new(),
            roots: Vec::new(),
            root_groups: Vec::new(),
            groups: BTreeMap::new(),
            root_tactic_timeouts: BTreeMap::new(),
            theory_tactic_timeouts: BTreeMap::new(),
            tactic_timeout: None,
            _install_dependencies_first: false,
        }
    }
}

fn default_members() -> Vec<String> {
    vec![".".to_owned()]
}

impl Project {
    /// Finds the manifest in the start directory or its parents.
    pub(crate) fn discover(source_dir: Option<PathBuf>) -> Result<Self> {
        Self::discover_optional(source_dir)?.context(concat!(
            "no holbuild.toml or holproject.toml found in ",
            "--source-dir/current directory or parents",
        ))
    }

    pub(crate) fn discover_optional(source_dir: Option<PathBuf>) -> Result<Option<Self>> {
        let cwd = env::current_dir().context("cannot read the current directory")?;
        let chosen = source_dir.or_else(|| env::var_os("HOLBUILD_SOURCE_DIR").map(PathBuf::from));
        let original = env::var_os("HOLBUILD_ORIG_CWD").map_or(cwd, PathBuf::from);
        let start = normalize(&std::path::absolute(
            chosen.as_deref().unwrap_or(&original),
        )?);
        let Some(manifest) = start.ancestors().find_map(manifest_in) else {
            return Ok(None);
        };
        let root = manifest
            .parent()
            .map_or_else(PathBuf::new, Path::to_path_buf);
        let artifact_root = if chosen.is_some() {
            original
        } else {
            root.clone()
        };
        let local = LocalConfig::read(&root)?;
        let project = Self::load(&manifest, root, artifact_root, local)
            .with_context(|| manifest.display().to_string())?;
        if project.name == "hol" {
            bail!("conflicting package identity for name hol");
        }
        Ok(Some(project))
    }

    fn load(
        manifest: &Path,
        root: PathBuf,
        artifact_root: PathBuf,
        local: LocalConfig,
    ) -> Result<Self> {
        let text = fs::read_to_string(manifest).context("cannot read manifest")?;
        Self::parse(&text, manifest, root, artifact_root, local)
    }

    fn parse(
        text: &str,
        manifest: &Path,
        root: PathBuf,
        artifact_root: PathBuf,
        local: LocalConfig,
    ) -> Result<Self> {
        MANIFEST_PARSES.with(|count| count.set(count.get() + 1));
        let Manifest {
            holbuild,
            project,
            run,
            heap,
            executable,
            build,
            dependencies,
            actions,
            generate,
            generate_templates,
        } = description::parse_toml(text, description::ConfigFile::Manifest)?;
        if let Some(table) = holbuild {
            table.check()?;
        }
        if project.name.is_empty() {
            bail!("project.name must not be empty");
        }
        check_safe_name("project.name", &project.name)?;
        let tactic_timeout = local.build.tactic_timeout.or(build.tactic_timeout);
        let theory_tactic_timeouts = build.theory_tactic_timeouts.clone();
        let mut sources = SourceSelection::new(build)?;
        let dependencies = dependency::parse_all(dependencies)?;
        let overrides = local
            .overrides
            .into_iter()
            .map(|(name, fields)| {
                let rule = fields.parse(&root, &name)?;
                Ok((name, rule))
            })
            .collect::<Result<IndexMap<_, _>>>()?;
        let runtime = description::Runtime::new(run, heap, executable)?;
        let actions = Arc::new(actions::parse(actions)?);
        let generators = Arc::new(Generators::parse(generate, &generate_templates)?);
        let definition_ids = description::DefinitionIds::new(
            &project,
            &sources,
            &dependencies,
            &runtime,
            &actions,
            &generators,
        );
        sources.apply_local(local.build.exclude, local.build.exclude_globs)?;
        Ok(Self {
            root,
            manifest: manifest.to_owned(),
            artifact_root,
            name: project.name,
            version: project.version,
            runtime,
            definition_ids,
            tactic_timeout,
            theory_tactic_timeouts,
            sources,
            dependencies,
            overrides,
            actions,
            generators,
            jobs: local
                .build
                .jobs
                .map(|jobs| {
                    usize::try_from(jobs)
                        .ok()
                        .and_then(NonZeroUsize::new)
                        .ok_or_else(|| {
                            anyhow!(".holconfig.toml build.jobs must be a positive integer")
                        })
                })
                .transpose()?,
            remote_cache: local.remote_cache,
            gc: local.gc,
            checkpoint_limit_gb: local.build.checkpoint_limit_gb.map_or(Ok(5), |gb| {
                u64::try_from(gb).ok().filter(|gb| *gb > 0).ok_or_else(|| {
                    anyhow!(".holconfig.toml build.checkpoint_limit_gb must be a positive integer")
                })
            })?,
        })
    }

    fn planning_inputs(&self, fields: &mut Vec<String>) -> Result<()> {
        fields.extend([
            self.name.clone(),
            self.root.display().to_string(),
            self.artifact_root.display().to_string(),
            self.manifest.display().to_string(),
            self.sources.members.join("\x02"),
            self.sources.excludes.join("\x02"),
            self.sources.exclude_globs.join("\x02"),
            std::fs::read_to_string(&self.manifest)?,
        ]);
        Ok(())
    }

    fn manifest_path(&self) -> &Path {
        &self.manifest
    }

    pub(crate) fn snapshot(&self) -> Result<PackageSnapshot> {
        PackageSnapshot::read(self.manifest_path())
    }

    pub(crate) fn git_dependencies(&self) -> impl Iterator<Item = (&str, &GitDependency)> {
        self.dependencies.iter().filter_map(|(name, dependency)| {
            if let Dependency::Git(dependency) = dependency {
                Some((name.as_str(), dependency))
            } else {
                None
            }
        })
    }

    pub(crate) fn capsule_version(&self) -> Option<&str> {
        self.version.as_deref()
    }

    pub(crate) fn holbuild_dir(&self) -> PathBuf {
        self.artifact_root.join(".holbuild")
    }

    /// This package's own sources, without its dependencies'.
    pub(crate) fn own_sources(&self) -> Result<Vec<Source>> {
        let package = Arc::new(Package {
            name: self.name.clone(),
            root: self.root.clone(),
            obj_dir: self.holbuild_dir().join("obj"),
            actions: Arc::clone(&self.actions),
            generators: Arc::clone(&self.generators),
            generator_diagnostics: GeneratorDiagnostics::Text,
            tier: 1,
            is_project_root: true,
            toolchain_dir: None,
            extra_outputs: None,
        });
        sources::discover(
            &self.sources,
            &package,
            &mut sources::Observations::new(None),
            false,
        )
    }
}

impl LocalConfig {
    fn read(root: &Path) -> Result<Self> {
        let path = root.join(".holconfig.toml");
        let Ok(text) = fs::read_to_string(&path) else {
            return Ok(Self::default());
        };
        description::parse_toml(&text, description::ConfigFile::Local)
            .with_context(|| path.display().to_string())
    }
}

impl SourceSelection {
    fn new(build: Build) -> Result<Self> {
        let members = package_relative_paths("build.members", build.members)?;
        let (excludes, mut exclude_globs) = split_excludes("build.exclude", build.exclude)?;
        exclude_globs.extend(package_relative_paths(
            "build.exclude_globs",
            build.exclude_globs,
        )?);
        let root_groups = build
            .root_groups
            .iter()
            .map(|name| Ok(group_name(name)?.to_owned()))
            .collect::<Result<Vec<_>>>()?;
        for (name, group) in &build.groups {
            group.check(name)?;
        }
        for root in &build.roots {
            if root.starts_with('@') {
                group_name(root)?;
            } else {
                package_relative("build.roots", root)?;
            }
        }
        for group in &root_groups {
            if !build.groups.contains_key(group) {
                bail!("unknown group in build.root_groups: {group}");
            }
        }
        let root_tactic_timeouts = root_timeouts(
            &build.roots,
            &root_groups,
            &build.groups,
            build.root_tactic_timeouts,
        )?;
        Ok(Self {
            members,
            excludes,
            exclude_globs,
            roots: build.roots,
            root_groups,
            groups: build.groups,
            root_tactic_timeouts,
        })
    }

    fn apply_local(&mut self, excludes: Vec<String>, globs: Vec<String>) -> Result<()> {
        let (paths, deprecated_globs) = split_excludes(".holconfig.toml build.exclude", excludes)?;
        self.excludes.extend(paths);
        self.exclude_globs.extend(deprecated_globs);
        self.exclude_globs.extend(package_relative_paths(
            ".holconfig.toml build.exclude_globs",
            globs,
        )?);
        Ok(())
    }

    pub(crate) fn has_roots(&self) -> bool {
        !self.roots.is_empty() || !self.root_groups.is_empty()
    }
}

fn root_timeouts(
    roots: &[String],
    root_groups: &[String],
    groups: &BTreeMap<String, Group>,
    timeouts: BTreeMap<String, f64>,
) -> Result<BTreeMap<String, Option<f64>>> {
    timeouts
        .into_iter()
        .map(|(root, timeout)| {
            if root.starts_with('@') {
                bail!(
                    "build.root_tactic_timeouts must reference a concrete root, not a group: {root}"
                );
            }
            package_relative("build.root_tactic_timeouts", &root)?;
            let in_group = root_groups
                .iter()
                .map(String::as_str)
                .chain(roots.iter().filter_map(|root| root.strip_prefix('@')))
                .filter_map(|name| groups.get(name))
                .any(|group| group.matches(&root));
            if !roots.contains(&root) && !in_group {
                bail!("build.root_tactic_timeouts references unknown root: {root}");
            }
            if timeout < 0.0 || !timeout.is_finite() {
                bail!("tactic_timeout must be finite and non-negative");
            }
            Ok((root, (timeout > 0.0).then_some(timeout)))
        })
        .collect()
}

pub(crate) fn group_name(token: &str) -> Result<&str> {
    let name = token.strip_prefix('@').unwrap_or(token);
    if !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
    {
        return Ok(name);
    }
    if token.starts_with('@') {
        bail!("invalid group reference \"{token}\"");
    }
    bail!("invalid group name \"{token}\": use [A-Za-z0-9_-]");
}

impl Group {
    fn check(&self, name: &str) -> Result<()> {
        if name.starts_with('@') {
            bail!("invalid group name \"{name}\": use [A-Za-z0-9_-]");
        }
        group_name(name)?;
        if self.include.is_empty() && self.include_globs.is_empty() {
            bail!("group {name}: needs a non-empty include or include_globs");
        }
        for (key, paths) in [("include", &self.include), ("exclude", &self.exclude)] {
            let field = format!("build.groups.{name}.{key}");
            for path in paths {
                concrete_package_relative(&field, path)?;
            }
        }
        for (key, paths) in [
            ("include_globs", &self.include_globs),
            ("exclude_globs", &self.exclude_globs),
        ] {
            let field = format!("build.groups.{name}.{key}");
            for path in paths {
                package_relative(&field, path)?;
            }
        }
        Ok(())
    }

    pub(crate) fn matches(&self, relative: &str) -> bool {
        path_matches(&self.include, &self.include_globs, relative)
            && !path_matches(&self.exclude, &self.exclude_globs, relative)
    }
}

pub(crate) fn path_matches(paths: &[String], globs: &[String], relative: &str) -> bool {
    paths.iter().any(|prefix| {
        relative == prefix
            || relative
                .strip_prefix(prefix.as_str())
                .is_some_and(|rest| rest.starts_with('/'))
    }) || globs
        .iter()
        .any(|glob| wildcard_match(glob.as_bytes(), relative.as_bytes()))
}

/// `*` matches any run of characters, `/` included; `?` matches one.
pub(crate) fn wildcard_match(pattern: &[u8], text: &[u8]) -> bool {
    match pattern.split_first() {
        None => text.is_empty(),
        Some((b'*', rest)) => (0..=text.len()).any(|skip| wildcard_match(rest, &text[skip..])),
        Some((&head, rest)) => text.split_first().is_some_and(|(&first, tail)| {
            (head == b'?' || head == first) && wildcard_match(rest, tail)
        }),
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
    normalize(&root.join(path))
}

fn normalize(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::ParentDir => {
                normalized.pop();
            }
            Component::CurDir => {}
            _ => normalized.push(component.as_os_str()),
        }
    }
    normalized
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

fn check_safe_name(field: &str, name: &str) -> Result<()> {
    let safe = !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-'));
    if !safe || name == "." || name == ".." {
        bail!("{field} must be a safe dependency name: {name}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::wildcard_match;

    #[test]
    fn stars_cross_directories() {
        assert!(wildcard_match(b"src/*.sml", b"src/a/b.sml"));
        assert!(wildcard_match(b"src/?.sml", b"src/a.sml"));
        assert!(!wildcard_match(b"src/?.sml", b"src/ab.sml"));
    }
}

use std::cell::Cell;
use std::collections::BTreeSet;
use std::fs::OpenOptions;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, anyhow, bail};
use indexmap::IndexMap;

use super::dependency::{Dependency, GitDependency, Override};
use super::description::{Provenance, fields};
use super::git::{GitCache, display_git};
use super::{GeneratorDiagnostics, LocalConfig, MANIFEST_PARSES, Project, manifest_in, under};
use crate::plan::Plan;
use crate::sources::{self, Kind, OutputRoot, Package, Source};
use crate::targets::Selection;
use crate::toolchain::{self, Kernel, Toolchain};

pub(crate) struct Graph<'a> {
    root: &'a Project,
    hol: Option<GitDependency>,
    packages: IndexMap<String, Materialized>,
    order: Vec<String>,
    git: GitCache,
    cache_root: &'a Path,
    kernel: Kernel,
    parses_before_resolve: usize,
    generator_diagnostics: GeneratorDiagnostics,
}

struct Materialized {
    project: Project,
    toolchain_dir: Option<PathBuf>,
    provenance: Provenance,
}

struct Location {
    root: PathBuf,
    manifest: PathBuf,
    source_root: PathBuf,
    toolchain_dir: Option<PathBuf>,
}

impl<'a> Graph<'a> {
    pub(crate) fn resolve(root: &'a Project, cache_root: &'a Path, kernel: Kernel) -> Result<Self> {
        let mut graph = Self {
            root,
            hol: None,
            packages: IndexMap::new(),
            order: Vec::new(),
            git: GitCache::new(cache_root, &root.holbuild_dir()),
            cache_root,
            kernel,
            parses_before_resolve: MANIFEST_PARSES.with(Cell::get),
            generator_diagnostics: GeneratorDiagnostics::Text,
        };
        let mut seen = IndexMap::new();
        graph.visit(root, &mut seen)?;
        graph.order = seen.into_keys().collect();
        if graph.hol.is_none() {
            bail!("dependency graph must contain exactly one hol dependency");
        }
        Ok(graph)
    }

    pub(crate) fn with_generator_diagnostics(mut self, diagnostics: GeneratorDiagnostics) -> Self {
        self.generator_diagnostics = diagnostics;
        self
    }

    pub(crate) fn hol(&self) -> Result<&GitDependency> {
        self.hol
            .as_ref()
            .ok_or_else(|| anyhow!("dependency graph must contain exactly one hol dependency"))
    }

    fn visit(&mut self, owner: &Project, seen: &mut IndexMap<String, Dependency>) -> Result<()> {
        for (name, dependency) in &owner.dependencies {
            if let Dependency::Shim { from, .. } = dependency
                && self.root.overrides.contains_key(name)
            {
                bail!(
                    "{}: overrides.{name} cannot override a from/path/manifest package; override its source dependency {from} instead",
                    owner.manifest_path().display()
                );
            }
            if let Dependency::Git(dependency) = dependency
                && name == "hol"
            {
                self.record_hol(dependency)?;
                seen.entry(name.clone())
                    .or_insert_with(|| Dependency::Git(dependency.clone()));
                continue;
            }
            if remember(seen, name, dependency)? {
                continue;
            }
            if name == &self.root.name {
                bail!("conflicting package identity for name {name}");
            }
            let package = self.parse_package(owner, name, dependency)?;
            let index = self.packages.len();
            self.visit(&package.project, seen)?;
            self.packages.shift_insert(index, name.clone(), package);
        }
        Ok(())
    }

    fn record_hol(&mut self, dependency: &GitDependency) -> Result<()> {
        if let Some(previous) = &self.hol {
            if previous.rev != dependency.rev {
                bail!("conflicting dependency hol");
            }
        } else {
            let declared = match self.root.dependencies.get("hol") {
                Some(Dependency::Git(root)) if root.rev == dependency.rev => root,
                _ => dependency,
            };
            self.hol = Some(declared.clone());
        }
        Ok(())
    }

    fn parse_package(
        &mut self,
        owner: &Project,
        name: &str,
        dependency: &Dependency,
    ) -> Result<Materialized> {
        let location = self.location(owner, name, dependency)?;
        let artifact_root = self.root.holbuild_dir().join("packages").join(name);
        let provenance = self.provenance(owner, name, dependency, location.source_root);
        let manifest = location.manifest;
        if !manifest.is_file() {
            bail!(
                "dependency {name} manifest not found: {}",
                manifest.display()
            );
        }
        let project = Project::load(
            &manifest,
            location.root,
            artifact_root,
            LocalConfig::default(),
        )
        .with_context(|| manifest.display().to_string())?;
        if project.name != name {
            bail!(
                "dependency {name} manifest {} declares project.name = {}",
                manifest.display(),
                project.name
            );
        }
        if !project.generators.entries.is_empty() {
            let source = match dependency {
                Dependency::Git(dependency) => Some((name, dependency)),
                Dependency::Shim { from, .. } => match &owner.dependencies[from] {
                    Dependency::Git(git) => Some((from.as_str(), git)),
                    Dependency::Shim { .. } => None,
                },
            };
            if let Some((source_name, git)) = source {
                self.materialize_checkout(source_name, git, false)?;
            }
        }
        Ok(Materialized {
            project,
            toolchain_dir: location.toolchain_dir,
            provenance,
        })
    }

    fn location(
        &mut self,
        owner: &Project,
        name: &str,
        dependency: &Dependency,
    ) -> Result<Location> {
        match dependency {
            Dependency::Git(dependency) => {
                let root = self.checkout(name, dependency)?;
                let manifest = manifest_in(&root).ok_or_else(|| {
                    anyhow!("dependency {name} manifest not found: no holbuild.toml or holproject.toml in {}", root.display())
                })?;
                Ok(Location {
                    source_root: root.clone(),
                    root,
                    manifest,
                    toolchain_dir: None,
                })
            }
            Dependency::Shim {
                from,
                path,
                manifest,
            } => {
                let Dependency::Git(dependency) = &owner.dependencies[from] else {
                    unreachable!("shim declarations resolve to Git dependencies");
                };
                let base = self.checkout(from, dependency)?;
                let root = under(&base, path);
                let toolchain_dir =
                    (from == "hol").then(|| root.strip_prefix(&base).unwrap_or(&root).to_owned());
                let manifest_root = owner.manifest_path().parent().unwrap_or(&owner.root);
                Ok(Location {
                    root,
                    manifest: under(manifest_root, manifest),
                    source_root: base,
                    toolchain_dir,
                })
            }
        }
    }

    fn checkout(&mut self, name: &str, dependency: &GitDependency) -> Result<PathBuf> {
        if name == "hol" {
            return Toolchain::holdir_for(dependency, self.cache_root, self.kernel);
        }
        self.materialize_checkout(name, dependency, true)
    }

    fn materialize_checkout(
        &mut self,
        name: &str,
        dependency: &GitDependency,
        shared: bool,
    ) -> Result<PathBuf> {
        if name == "hol" {
            return Toolchain::holdir_for(dependency, self.cache_root, self.kernel);
        }
        match self.root.overrides.get(name) {
            Some(Override::Path(path)) => Ok(path.clone()),
            Some(Override::Git(git)) => {
                let alternate = GitDependency {
                    git: git.clone(),
                    rev: dependency.rev.clone(),
                };
                self.git.materialize(name, &alternate, shared)
            }
            None => self.git.materialize(name, dependency, shared),
        }
    }

    pub(crate) fn write_context(&self) -> Result<()> {
        let hol_dependency = self.hol()?;
        let holdir = Toolchain::holdir_for(hol_dependency, self.cache_root, self.kernel)?;
        let hol = self.implicit_hol(holdir.clone())?;
        let hol_provenance = self.provenance(
            self.root,
            "hol",
            &Dependency::Git(hol_dependency.clone()),
            holdir,
        );
        let builtin = Path::new("builtin:HOLDIR");
        let root = self.root;
        root.describe_manifest();
        Provenance::working_tree(&root.root).describe(
            root,
            root.manifest_path(),
            &root.holbuild_dir(),
        );
        for name in &self.order {
            if name == "hol" {
                hol_provenance.describe(&hol, builtin, &hol.artifact_root);
            } else {
                let package = &self.packages[name];
                let project = &package.project;
                package.provenance.describe(
                    project,
                    project.manifest_path(),
                    &project.artifact_root,
                );
            }
        }
        for (name, dependency) in &root.dependencies {
            self.describe_dependency(name, dependency, &hol, builtin);
        }
        for (name, rule) in &root.overrides {
            match rule {
                Override::Path(path) => println!("override: {name} path -> {}", path.display()),
                Override::Git(git) => println!("override: {name} git -> {}", display_git(git)),
            }
        }
        root.describe_settings();
        Ok(())
    }

    fn describe_dependency(
        &self,
        name: &str,
        dependency: &Dependency,
        hol: &Project,
        builtin: &Path,
    ) {
        let mut fields = match dependency {
            Dependency::Git(git) => vec![
                format!("git={}", display_git(&git.git)),
                format!("rev={}", git.rev),
            ],
            Dependency::Shim {
                from,
                path,
                manifest,
            } => {
                vec![
                    format!("from={from}"),
                    format!("path={path}"),
                    format!("manifest={manifest}"),
                ]
            }
        };
        match self.root.overrides.get(name) {
            Some(Override::Path(path)) => fields.push(format!("override={}", path.display())),
            Some(Override::Git(git)) => fields.push(format!("override-git={}", display_git(git))),
            None => (),
        }
        let (root, manifest) = if name == "hol" {
            (&hol.root, builtin)
        } else {
            let package = &self.packages[name].project;
            (&package.root, package.manifest_path())
        };
        fields.extend([
            format!("local={}", root.display()),
            format!("resolved-manifest={}", manifest.display()),
        ]);
        println!("dependency: {name} [{}]", fields.join(", "));
    }

    fn provenance(
        &self,
        owner: &Project,
        name: &str,
        dependency: &Dependency,
        source_root: PathBuf,
    ) -> Provenance {
        let variant = match self.kernel {
            Kernel::Standard => "standard",
            Kernel::Tracing => "tracing",
        };
        let (origin, definition, content_definition, backing, git) = match dependency {
            Dependency::Git(git) if name == "hol" => {
                let origin = format!(
                    "implicit-hol:{variant}:{}@{}",
                    display_git(&git.git),
                    git.rev
                );
                let definition = "implicit-hol-manifest".to_owned();
                (origin, definition.clone(), definition, name, git)
            }
            Dependency::Git(git) => (
                format!("dependency:{name}"),
                fields(["dependency-manifest", name]),
                "dependency-manifest".to_owned(),
                name,
                git,
            ),
            Dependency::Shim {
                from,
                path,
                manifest,
            } => {
                let Dependency::Git(git) = &owner.dependencies[from] else {
                    unreachable!("shim declarations resolve to Git dependencies");
                };
                let definition = fields(["shim-manifest", from, path, manifest]);
                (
                    format!("shim:{name} from {from}"),
                    definition.clone(),
                    definition,
                    from.as_str(),
                    git,
                )
            }
        };
        let snapshot = |url: &str| {
            if backing == "hol" {
                fields(["toolchain-v1", url, &git.rev, variant])
            } else {
                fields(["git-v1", url, &git.rev])
            }
        };
        Provenance {
            origin,
            definition,
            content_definition,
            source_root,
            snapshot: snapshot(&git.git),
            display_snapshot: snapshot(&display_git(&git.git)),
            retrieval: self.retrieval(backing, &git.git),
        }
    }

    fn retrieval(&self, name: &str, url: &str) -> String {
        if name == "hol" {
            return "toolchain-cache".to_owned();
        }
        let declared = display_git(url);
        match self.root.overrides.get(name) {
            Some(Override::Path(path)) => format!("trusted-path:{}", path.display()),
            Some(Override::Git(git)) => {
                format!("alternate-git:{} (declared {declared})", display_git(git))
            }
            None => format!("declared-git:{declared}"),
        }
    }

    fn implicit_hol(&self, holdir: PathBuf) -> Result<Project> {
        let (path, text) = toolchain::read_package_manifest(&holdir)?;
        let artifact_root = self.root.holbuild_dir().join("packages/hol");
        let project = Project::parse(&text, &path, holdir, artifact_root, LocalConfig::default())
            .with_context(|| path.display().to_string())?;
        if let Some(path) = std::env::var_os("HOLBUILD_TEST_PACKAGE_PARSE_COUNT") {
            let count = MANIFEST_PARSES.with(Cell::get) - self.parses_before_resolve;
            writeln!(
                OpenOptions::new().create(true).append(true).open(path)?,
                "{count}"
            )?;
        }
        Ok(project)
    }

    fn hol_provenance(&self, holdir: &Path) -> Result<Provenance> {
        let dependency = Dependency::Git(self.hol()?.clone());
        Ok(self.provenance(self.root, "hol", &dependency, holdir.to_owned()))
    }

    pub(crate) fn reset_extra_output_roots(&self, toolchain: &Toolchain) -> Result<()> {
        self.reset_extra_output_roots_at(&toolchain.holdir)
    }

    fn reset_extra_output_roots_at(&self, holdir: &Path) -> Result<()> {
        let holbuild = self.root.holbuild_dir();
        let hol = OutputRoot::new(
            &holbuild.join("packages/hol"),
            self.hol_provenance(holdir)?.output_identity(holdir),
        );
        hol.reset(&holbuild, "hol")?;
        for entry in self.packages.values() {
            let project = &entry.project;
            OutputRoot::new(
                &project.artifact_root,
                entry.provenance.output_identity(&project.root),
            )
            .reset(&holbuild, &project.name)?;
        }
        Ok(())
    }

    pub(crate) fn planning_inputs(&self, toolchain: &Toolchain) -> Result<Vec<String>> {
        let config = self.root.root.join(".holconfig.toml");
        let mut settings = vec![
            toolchain.holdir.display().to_string(),
            self.kernel.name().to_owned(),
            toolchain.analyser_identity.clone(),
            crate::files::read_optional(&config)?.unwrap_or_else(|| "\x01".to_owned()),
        ];
        self.root.planning_inputs(&mut settings)?;
        for entry in self.packages.values() {
            entry.project.planning_inputs(&mut settings)?;
            settings.push(entry.provenance.output_identity(&entry.project.root));
        }
        Ok(settings)
    }

    pub(crate) fn sources(&self, toolchain: &Toolchain) -> Result<Vec<Source>> {
        self.sources_at(&toolchain.holdir)
    }

    pub(crate) fn sources_for_clean(&self) -> Result<Vec<Source>> {
        let holdir = Toolchain::holdir_for(self.hol()?, self.cache_root, self.kernel)?;
        self.reset_extra_output_roots_at(&holdir)?;
        self.sources_at(&holdir)
    }

    fn sources_at(&self, holdir: &Path) -> Result<Vec<Source>> {
        let mut all = self.package_sources(self.root, &self.root.holbuild_dir(), None, None)?;
        let hol = self.implicit_hol(holdir.to_owned())?;
        all.extend(self.package_sources(
            &hol,
            &hol.artifact_root,
            Some(PathBuf::new()),
            Some(&self.hol_provenance(holdir)?),
        )?);
        for package in self.packages.values() {
            all.extend(self.package_sources(
                &package.project,
                &package.project.artifact_root,
                package.toolchain_dir.clone(),
                Some(&package.provenance),
            )?);
        }
        sources::order(&mut all)?;
        Ok(all)
    }

    fn package_sources(
        &self,
        project: &Project,
        artifacts: &Path,
        toolchain_dir: Option<PathBuf>,
        provenance: Option<&Provenance>,
    ) -> Result<Vec<Source>> {
        let package = Arc::new(Package {
            name: project.name.clone(),
            root: project.root.clone(),
            obj_dir: artifacts.join("obj"),
            actions: Arc::clone(&project.actions),
            generators: Arc::clone(&project.generators),
            generator_diagnostics: self.generator_diagnostics,
            tier: self.tier(project, &mut BTreeSet::new()),
            is_project_root: project.name == self.root.name,
            toolchain_dir,
        });
        let mut sources = sources::discover(&project.sources, &package)?;
        if let Some(provenance) = provenance {
            OutputRoot::new(artifacts, provenance.output_identity(&project.root)).admit(
                &project.sources,
                &package,
                &mut sources,
            )?;
        }
        for name in project.actions.keys() {
            if !sources.iter().any(|source| &source.logical == name) {
                bail!(
                    "action policy references unknown target {}:{name}",
                    project.name
                );
            }
        }
        Ok(sources)
    }

    pub(crate) fn warn_unreachable(&self, sources: &[Source], plan: &Plan<'_>) {
        let rooted = std::iter::once(self.root)
            .chain(self.packages.values().map(|package| &package.project))
            .filter(|project| {
                !project.sources.roots.is_empty() || !project.sources.root_groups.is_empty()
            })
            .map(|project| &project.name)
            .collect::<BTreeSet<_>>();
        let reachable = plan
            .nodes
            .iter()
            .map(|node| node.source.key())
            .collect::<BTreeSet<_>>();
        let omitted: Vec<_> = sources
            .iter()
            .filter(|source| {
                source.kind == Kind::TheoryScript
                    && rooted.contains(&source.package.name)
                    && !reachable.contains(&source.key())
            })
            .collect();
        if omitted.is_empty() {
            return;
        }
        eprintln!(
            "holbuild: warning: {} discoverable theory script(s) are not reachable from build.roots",
            omitted.len()
        );
        for source in omitted.iter().take(20) {
            eprintln!(
                "holbuild: warning:   unreachable: {} ({})",
                source.label(),
                source.logical
            );
        }
        if omitted.len() > 20 {
            eprintln!("holbuild: warning:   ... {} more", omitted.len() - 20);
        }
    }

    pub(crate) fn targets(
        &self,
        sources: &[Source],
        targets: &[String],
        first_word: Option<&str>,
    ) -> Result<Vec<usize>> {
        fn selection<'a>(project: &'a Project, sources: &'a [Source]) -> Selection<'a> {
            Selection {
                sources,
                package_name: &project.name,
                package_root: &project.root,
                rules: &project.sources,
            }
        }
        let root = selection(self.root, sources);
        let names = if targets.is_empty() {
            let configured = std::iter::once(self.root)
                .chain(self.packages.values().map(|package| &package.project))
                .filter(|project| project.sources.has_roots())
                .map(|project| selection(project, sources).default_names());
            let mut configured = configured.peekable();
            if configured.peek().is_none() {
                root.root_names()
            } else {
                configured
                    .collect::<Result<Vec<_>>>()?
                    .into_iter()
                    .flatten()
                    .collect()
            }
        } else {
            root.explicit_names(targets)?
        };
        root.indices(names, first_word)
    }

    fn tier<'p>(&'p self, current: &'p Project, visiting: &mut BTreeSet<&'p str>) -> usize {
        if !visiting.insert(&current.name) {
            return 1;
        }
        let depth = current
            .dependencies
            .keys()
            .filter_map(|name| self.packages.get(name))
            .filter(|package| package.toolchain_dir.is_none())
            .map(|package| self.tier(&package.project, visiting))
            .max()
            .unwrap_or(0);
        visiting.remove(current.name.as_str());
        depth + 1
    }
}

fn remember(
    seen: &mut IndexMap<String, Dependency>,
    name: &str,
    dependency: &Dependency,
) -> Result<bool> {
    if let Some(previous) = seen.get(name) {
        if previous != dependency {
            bail!("conflicting dependency {name}");
        }
        return Ok(true);
    }
    seen.insert(name.to_owned(), dependency.clone());
    Ok(false)
}

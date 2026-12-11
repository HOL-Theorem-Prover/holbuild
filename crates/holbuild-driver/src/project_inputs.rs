use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, anyhow};
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer};

use crate::project::{self, SourceSelection};
use crate::sources::{self, Kind, Package, Source};

pub(crate) const MANIFESTS: [&str; 3] = ["holbuild.toml", "holproject.toml", ".holconfig.toml"];

pub(crate) struct ProjectInputs {
    pub(crate) root: PathBuf,
    manifest: Inventory,
    local: LocalInputs,
}

#[derive(Deserialize)]
struct Inventory {
    project: Name,
    #[serde(default)]
    build: BuildInputs,
    #[serde(default)]
    generate: Vec<Generator>,
    #[serde(default)]
    heap: Vec<Image>,
    #[serde(default)]
    executable: Vec<Image>,
    #[serde(default)]
    actions: BTreeMap<String, ActionInputs>,
    #[serde(default)]
    dependencies: BTreeMap<String, Location>,
    #[serde(default)]
    run: RunInputs,
}

#[derive(Deserialize)]
pub(crate) struct Image {
    name: String,
    #[serde(default)]
    pub(crate) output: PathBuf,
    #[serde(default)]
    pub(crate) objects: Vec<String>,
    pub(crate) main: Option<String>,
}

#[derive(Deserialize)]
struct Name {
    name: String,
}

#[derive(Default, Deserialize)]
struct LocalInputs {
    #[serde(default)]
    overrides: BTreeMap<String, Location>,
    #[serde(default)]
    build: BuildInputs,
}

#[derive(Default, Deserialize)]
struct BuildInputs {
    members: Option<Vec<String>>,
    #[serde(default)]
    exclude: Vec<String>,
    #[serde(default)]
    exclude_globs: Vec<String>,
    #[serde(default, deserialize_with = "group_names")]
    groups: BTreeSet<String>,
}

fn group_names<'de, D: Deserializer<'de>>(deserializer: D) -> Result<BTreeSet<String>, D::Error> {
    struct GroupNames;

    impl<'de> Visitor<'de> for GroupNames {
        type Value = BTreeSet<String>;

        fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
            out.write_str("a table of build groups")
        }

        fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Self::Value, M::Error> {
            let mut names = BTreeSet::new();
            while let Some((name, IgnoredAny)) = map.next_entry()? {
                names.insert(name);
            }
            Ok(names)
        }
    }

    deserializer.deserialize_map(GroupNames)
}

#[derive(Deserialize)]
struct Location {
    path: Option<PathBuf>,
}

#[derive(Deserialize)]
struct Generator {
    #[serde(default)]
    inputs: Vec<String>,
    outputs: Vec<String>,
}

#[derive(Deserialize)]
struct ActionInputs {
    #[serde(default)]
    extra_inputs: Vec<String>,
    #[serde(default)]
    extra_deps: Vec<String>,
}

#[derive(Default, Deserialize)]
pub(crate) struct RunInputs {
    pub(crate) heap: Option<PathBuf>,
    #[serde(default)]
    pub(crate) loads: Vec<String>,
}

impl ProjectInputs {
    pub(crate) fn discover(source_dir: Option<&Path>) -> Result<Self> {
        let root = Self::find_root(source_dir)?;
        Self::read(&root)
    }

    pub(crate) fn find_root(source_dir: Option<&Path>) -> Result<PathBuf> {
        let chosen = source_dir
            .map(Path::to_path_buf)
            .or_else(|| env::var_os("HOLBUILD_SOURCE_DIR").map(PathBuf::from))
            .unwrap_or(env::current_dir()?);
        std::path::absolute(chosen)?.ancestors()
            .find(|path| project::has_manifest(path))
            .map(Path::to_path_buf)
            .ok_or_else(|| anyhow!("no holbuild.toml or holproject.toml found in --source-dir/current directory or parents"))
    }

    pub(crate) fn read(root: &Path) -> Result<Self> {
        let manifest = MANIFESTS[..2]
            .iter()
            .map(|name| root.join(name))
            .find(|path| path.is_file())
            .context("no project manifest")?;
        let local = root.join(MANIFESTS[2]);
        Ok(Self {
            root: root.to_path_buf(),
            manifest: toml::from_str(&fs::read_to_string(manifest)?)?,
            local: if local.is_file() {
                toml::from_str(&fs::read_to_string(local)?)?
            } else {
                LocalInputs::default()
            },
        })
    }

    pub(crate) fn image(&self, kind: &str, name: &str) -> Option<&Image> {
        let images = if kind == "heap" {
            &self.manifest.heap
        } else {
            &self.manifest.executable
        };
        images.iter().find(|image| image.name == name)
    }

    pub(crate) fn members(&self) -> &[String] {
        self.manifest.build.members.as_deref().unwrap_or(&[])
    }

    pub(crate) fn run(&self) -> &RunInputs {
        &self.manifest.run
    }

    pub(crate) fn declared_inputs(&self) -> impl Iterator<Item = &str> {
        self.manifest
            .generate
            .iter()
            .flat_map(|generator| generator.inputs.iter().chain(&generator.outputs))
            .chain(
                self.manifest
                    .actions
                    .values()
                    .flat_map(|action| action.extra_inputs.iter().chain(&action.extra_deps)),
            )
            .map(String::as_str)
    }

    pub(crate) fn sources(&self) -> Result<Vec<Source>> {
        let mut selection = SourceSelection {
            members: self
                .manifest
                .build
                .members
                .clone()
                .unwrap_or_else(|| vec![".".to_owned()]),
            excludes: Vec::new(),
            exclude_globs: self
                .manifest
                .build
                .exclude_globs
                .iter()
                .chain(&self.local.build.exclude_globs)
                .cloned()
                .collect(),
            roots: Vec::new(),
        };
        for path in self
            .manifest
            .build
            .exclude
            .iter()
            .chain(&self.local.build.exclude)
        {
            if path.contains(['*', '?']) {
                selection.exclude_globs.push(path.clone());
            } else {
                selection.excludes.push(path.clone());
            }
        }
        let package = Arc::new(Package {
            name: self.manifest.project.name.clone(),
            root: self.root.clone(),
            obj_dir: self.root.join(".holbuild/obj"),
            tier: 1,
        });
        sources::discover_selection(&selection, &package)
    }

    pub(crate) fn names(&self, command: &str) -> Vec<String> {
        match command {
            "heap" => image_names(&self.manifest.heap),
            "executable" => image_names(&self.manifest.executable),
            "build" | "export" | "action-spec" => {
                let mut names = self.inventory_names(false);
                names.extend(
                    self.manifest
                        .build
                        .groups
                        .iter()
                        .map(|name| format!("@{name}")),
                );
                names
            }
            "check" | "clean" | "execution-plan" | "run-action" => self.inventory_names(true),
            _ => Vec::new(),
        }
    }

    fn inventory_names(&self, theory_only: bool) -> Vec<String> {
        let mut names = Vec::new();
        let mut seen = BTreeSet::new();
        self.collect_names(theory_only, &mut seen, &mut names);
        names
    }

    fn collect_names(
        &self,
        theory_only: bool,
        visited: &mut BTreeSet<PathBuf>,
        names: &mut Vec<String>,
    ) {
        let Ok(root) = self.root.canonicalize() else {
            return;
        };
        if !visited.insert(root) {
            return;
        }
        names.extend(
            self.sources()
                .unwrap_or_default()
                .into_iter()
                .filter(|source| !theory_only || source.kind == Kind::TheoryScript)
                .map(|source| source.logical),
        );
        names.extend(
            self.manifest
                .generate
                .iter()
                .flat_map(|generator| &generator.outputs)
                .filter_map(|path| Path::new(path).file_name()?.to_str())
                .filter_map(sources::classify)
                .filter_map(|(kind, name)| {
                    (!theory_only || kind == Kind::TheoryScript).then_some(name)
                }),
        );
        for (alias, dependency) in &self.manifest.dependencies {
            if alias == "hol" {
                continue;
            }
            let location = self.local.overrides.get(alias).unwrap_or(dependency);
            if let Some(path) = &location.path
                && let Ok(inputs) = Self::read(&self.root.join(path))
            {
                inputs.collect_names(theory_only, visited, names);
            }
        }
    }
}

fn image_names(entries: &[Image]) -> Vec<String> {
    entries.iter().map(|entry| entry.name.clone()).collect()
}

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use anyhow::{Result, anyhow, bail};
use holbuild_core::sha256_hex;
use indexmap::IndexMap;
use serde::Deserialize;

use super::dependency::Dependency;
use super::{ActionRules, Generators, Group, Project, ProjectTable, SourceSelection};

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub(super) struct Run {
    heap: Option<String>,
    #[serde(default)]
    loads: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Image {
    name: String,
    output: String,
    #[serde(default)]
    objects: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Executable {
    name: String,
    output: String,
    #[serde(default)]
    objects: Vec<String>,
    main: Option<String>,
}

enum ImageKind {
    Heap,
    Executable(String),
}

pub(super) struct Runtime {
    run: Run,
    images: Vec<(Image, ImageKind)>,
}

impl Runtime {
    pub(super) fn new(run: Run, heap: Vec<Image>, executable: Vec<Executable>) -> Result<Self> {
        let images: Vec<_> = heap
            .into_iter()
            .map(|image| (image, ImageKind::Heap))
            .chain(executable.into_iter().map(|image| {
                let kind = ImageKind::Executable(image.main.unwrap_or_else(|| "main".to_owned()));
                (
                    Image {
                        name: image.name,
                        output: image.output,
                        objects: image.objects,
                    },
                    kind,
                )
            }))
            .collect();
        let mut names = BTreeSet::new();
        for (image, _) in &images {
            if !names.insert(&image.name) {
                bail!("duplicate heap/executable target name: {}", image.name);
            }
        }
        Ok(Self { run, images })
    }

    fn key_text(&self) -> String {
        let mut images: Vec<_> = self.images.iter().collect();
        images.sort_by_key(|(image, _)| &image.name);
        fields([
            "runtime-definition-v1",
            &optional(self.run.heap.as_deref().map(atom)),
            &strings(&self.run.loads),
            &sequence(images.into_iter().map(|(image, kind)| {
                let kind = match kind {
                    ImageKind::Heap => "heap".to_owned(),
                    ImageKind::Executable(main) => fields(["executable", main]),
                };
                fields([&image.name, &image.output, &strings(&image.objects), &kind])
            })),
        ])
    }

    pub(super) fn describe(&self) {
        if let Some(heap) = &self.run.heap {
            println!("run.heap: {heap}");
        }
        println!("run.loads: {}", self.run.loads.join(", "));
        for (image, kind) in &self.images {
            let kind = match kind {
                ImageKind::Heap => "heap".to_owned(),
                ImageKind::Executable(main) => format!("executable main={main}"),
            };
            println!(
                "heap: {} ({kind}) -> {} [{}]",
                image.name,
                image.output,
                image.objects.join(", ")
            );
        }
    }
}

pub(super) struct DefinitionIds {
    pub(super) canonical: String,
    pub(super) content: String,
    pub(super) metadata: String,
    source: String,
    entrypoint: String,
    dependency: String,
    runtime: String,
    generator: String,
    action_dependency: String,
    action_input: String,
    action_execution: String,
}

impl DefinitionIds {
    pub(super) fn new(
        project: &ProjectTable,
        sources: &SourceSelection,
        dependencies: &IndexMap<String, Dependency>,
        runtime: &Runtime,
        actions: &BTreeMap<String, ActionRules>,
        generators: &Generators,
    ) -> Self {
        let metadata = fields([
            "package-metadata-v1",
            &project.name,
            &optional(project.version.as_deref().map(atom)),
        ]);
        let source = fields([
            "source-definition-v1",
            &strings(&sources.members),
            &strings(&sources.excludes),
            &strings(&sources.exclude_globs),
        ]);
        let entrypoint = sources.entrypoint_text();
        let dependency = dependency_text(dependencies);
        let runtime = runtime.key_text();
        let generator = fields([
            "generator-definition-v1",
            &sequence(generators.entries.iter().map(|generator| {
                fields([
                    &generator.name,
                    &strings(&generator.command),
                    &strings(&generator.inputs),
                    &strings(&generator.outputs),
                    &strings(&generator.deps),
                ])
            })),
        ]);
        let action_dependency = fields([
            "action-dependency-policy-v1",
            &sequence(actions.iter().map(|(name, action)| {
                fields([name, &strings(&action.deps), &strings(&action.loads)])
            })),
        ]);
        let action_input = fields([
            "action-input-policy-v1",
            &sequence(
                actions
                    .iter()
                    .map(|(name, action)| fields([name, &strings(&action.inputs)])),
            ),
        ]);
        let action_execution = fields([
            "action-execution-policy-v1",
            &sequence(actions.iter().map(|(name, action)| {
                fields([
                    name.as_str(),
                    bool_text(action.impure),
                    bool_text(action.cache),
                    bool_text(action.always_reexecute),
                ])
            })),
        ]);
        let components = [
            source.as_str(),
            &entrypoint,
            &dependency,
            &runtime,
            &action_dependency,
            &action_input,
            &action_execution,
            &generator,
        ];
        let canonical = fields(
            ["package-definition-v1", &metadata]
                .into_iter()
                .chain(components),
        );
        let content = fields(std::iter::once("package-content-v1").chain(components));
        Self {
            canonical: sha256_hex(canonical),
            content: sha256_hex(content),
            metadata: sha256_hex(metadata),
            source: sha256_hex(source),
            entrypoint: sha256_hex(entrypoint),
            dependency: sha256_hex(dependency),
            runtime: sha256_hex(runtime),
            generator: sha256_hex(generator),
            action_dependency: sha256_hex(action_dependency),
            action_input: sha256_hex(action_input),
            action_execution: sha256_hex(action_execution),
        }
    }

    fn describe(&self) {
        println!("package-definition-id: {}", self.canonical);
        println!("metadata-id: {}", self.metadata);
        println!("source-definition-id: {}", self.source);
        println!("entrypoint-definition-id: {}", self.entrypoint);
        println!("dependency-definition-id: {}", self.dependency);
        println!("runtime-definition-id: {}", self.runtime);
        println!("generator-definition-id: {}", self.generator);
        println!("action-dependency-policy-id: {}", self.action_dependency);
        println!("action-input-policy-id: {}", self.action_input);
        println!("action-execution-policy-id: {}", self.action_execution);
    }
}

impl SourceSelection {
    fn entrypoint_text(&self) -> String {
        let groups = sequence(self.groups.iter().map(|(name, group)| group.key_text(name)));
        let timeouts = sequence(
            self.root_tactic_timeouts
                .iter()
                .map(|(root, timeout)| fields([root, &optional(timeout.map(real_text))])),
        );
        fields([
            "entrypoint-definition-v1",
            &strings(&self.roots),
            &strings(&self.root_groups),
            &groups,
            &timeouts,
        ])
    }

    fn describe(&self) {
        println!("members: {}", self.members.join(", "));
        println!("exclude: {}", self.excludes.join(", "));
        println!("exclude_globs: {}", self.exclude_globs.join(", "));
        println!("roots: {}", self.roots.join(", "));
        println!("root_groups: {}", self.root_groups.join(", "));
        for (name, group) in &self.groups {
            group.describe(name);
        }
        for (root, timeout) in &self.root_tactic_timeouts {
            println!(
                "root tactic_timeout: {root} = {}",
                timeout.map_or_else(|| "none".to_owned(), real_text)
            );
        }
    }
}

impl Group {
    fn key_text(&self, name: &str) -> String {
        fields([
            name,
            &strings(&self.include),
            &strings(&self.include_globs),
            &strings(&self.exclude),
            &strings(&self.exclude_globs),
            bool_text(self.allow_empty),
        ])
    }

    fn describe(&self, name: &str) {
        println!(
            "group: {name} include={} include_globs={} exclude={} exclude_globs={} allow_empty={}",
            self.include.join(", "),
            self.include_globs.join(", "),
            self.exclude.join(", "),
            self.exclude_globs.join(", "),
            self.allow_empty
        );
    }
}

fn dependency_text(dependencies: &IndexMap<String, Dependency>) -> String {
    let mut dependencies: Vec<_> = dependencies.iter().collect();
    dependencies.sort_by_key(|(name, _)| name.as_str());
    let deps = sequence(dependencies.into_iter().map(|(name, dep)| {
        let source = match dep {
            Dependency::Git(git) => fields(["git", &git.git, &git.rev]),
            Dependency::Shim {
                from,
                path,
                manifest,
            } => fields(["from", from, path, manifest]),
        };
        fields([name, &source])
    }));
    fields(["dependency-definition-v1", &deps])
}

impl Project {
    pub(super) fn describe_manifest(&self) {
        println!("manifest: {}", self.manifest.display());
        println!("root: {}", self.root.display());
        println!("artifact-root: {}", self.artifact_root.display());
        println!("name: {}", self.name);
        if let Some(version) = &self.version {
            println!("version: {version}");
        }
        self.definition_ids.describe();
        self.sources.describe();
        for (source, timeout) in &self.theory_tactic_timeouts {
            println!(
                "theory tactic_timeout: {source} = {}",
                timeout_text(*timeout)
            );
        }
    }

    pub(super) fn describe_settings(&self) {
        if let Some(jobs) = self.jobs {
            println!("local build.jobs: {jobs}");
        }
        if let Some(timeout) = self.tactic_timeout {
            println!("build.tactic_timeout: {}", timeout_text(timeout));
        }
        self.runtime.describe();
        for generator in &self.generators.entries {
            println!("generate: {}", generator.name);
        }
        for name in self.actions.keys() {
            println!("action: {name}");
        }
    }
}

pub(super) struct Provenance {
    pub(super) origin: String,
    pub(super) snapshot: String,
    pub(super) display_snapshot: String,
    pub(super) definition: String,
    pub(super) content_definition: String,
    pub(super) retrieval: String,
    pub(super) source_root: std::path::PathBuf,
}

impl Provenance {
    pub(super) fn working_tree(root: &Path) -> Self {
        Self {
            origin: "root".to_owned(),
            snapshot: "working-tree".to_owned(),
            display_snapshot: "working-tree".to_owned(),
            definition: "root-manifest".to_owned(),
            content_definition: "root-manifest".to_owned(),
            retrieval: "working-tree".to_owned(),
            source_root: root.to_owned(),
        }
    }

    pub(super) fn output_identity(&self, project_root: &Path) -> String {
        let resolve = |path: &Path| path.canonicalize().unwrap_or_else(|_| path.to_owned());
        format!(
            "{}\n{}\n{}\n{}",
            self.snapshot,
            self.retrieval,
            resolve(&self.source_root).display(),
            resolve(project_root).display()
        )
    }

    pub(super) fn describe(&self, project: &Project, manifest: &Path, artifact_root: &Path) {
        let name = &project.name;
        let content = sha256_hex(fields([
            "package-content-instance-v1",
            &project.definition_ids.content,
            &self.snapshot,
            &self.content_definition,
        ]));
        let identity = sha256_hex(fields([
            "package-instance-v2",
            name,
            &project.definition_ids.metadata,
            &content,
        ]));
        println!(
            "package: {name} [root={}, manifest={}, artifact-root={}]",
            project.root.display(),
            manifest.display(),
            artifact_root.display()
        );
        println!("package-identity: {name} {identity}");
        println!("package-origin: {name} {}", self.origin);
        println!("package-snapshot: {name} {}", self.display_snapshot);
        println!("package-definition-provenance: {name} {}", self.definition);
        println!("package-retrieval: {name} {}", self.retrieval);
        println!("package-source-root: {name} {}", self.source_root.display());
        println!("package-root: {name} {}", project.root.display());
    }
}

pub(super) fn fields<T: AsRef<str>>(values: impl IntoIterator<Item = T>) -> String {
    values
        .into_iter()
        .map(|value| atom(value.as_ref()))
        .collect::<Vec<_>>()
        .join("|")
}

fn atom(text: &str) -> String {
    format!("{}:{text}", text.len())
}

fn optional(value: Option<String>) -> String {
    value.map_or_else(|| "none".to_owned(), |value| format!("some({value})"))
}

fn sequence<T: AsRef<str>>(values: impl IntoIterator<Item = T>) -> String {
    format!(
        "[{}]",
        values
            .into_iter()
            .map(|value| atom(value.as_ref()))
            .collect::<Vec<_>>()
            .join(",")
    )
}

fn strings(values: &[String]) -> String {
    sequence(values)
}

fn bool_text(value: bool) -> &'static str {
    if value { "true" } else { "false" }
}

fn timeout_text(value: f64) -> String {
    if value == 0.0 {
        "none".to_owned()
    } else {
        real_text(value)
    }
}

fn real_text(value: f64) -> String {
    let text = value.to_string();
    if text.contains('.') {
        text
    } else {
        format!("{text}.0")
    }
}

pub(super) enum ConfigFile {
    Manifest,
    Local,
}

pub(super) fn parse_toml<'de, T: Deserialize<'de>>(text: &'de str, file: ConfigFile) -> Result<T> {
    toml::from_str(text).map_err(|mut error| {
        error.set_input(None);
        let rendered = error.to_string();
        let path = rendered
            .lines()
            .nth(1)
            .and_then(|line| line.strip_prefix("in `"))
            .and_then(|line| line.strip_suffix('`'))
            .unwrap_or_default();
        anyhow!(toml_error(error.message(), path, file))
    })
}

fn toml_error(message: &str, path: &str, file: ConfigFile) -> String {
    if let Some(key) = message
        .strip_prefix("unknown field `")
        .and_then(|rest| rest.split('`').next())
    {
        let table = path.strip_suffix(&format!(".{key}")).unwrap_or(path);
        let table = if table == key { "" } else { table };
        return unknown_field(key, table, file);
    }
    if matches!(
        (path, message),
        ("", "missing field `project`") | ("project", "missing field `name`")
    ) {
        return "manifest must declare [project] name".to_owned();
    }
    let key = path.rsplit('.').next().unwrap_or_default();
    if let Some((_, expected)) = message.split_once("expected ") {
        return wrong_type(key, path, expected);
    }
    message.to_owned()
}

fn unknown_field(key: &str, table: &str, file: ConfigFile) -> String {
    if key == "required_version" && table == "holbuild" {
        return "holbuild.required_version is not supported; use holbuild.minimum_version"
            .to_owned();
    }
    let table = match (file, table) {
        (ConfigFile::Local, "") => ".holconfig.toml".to_owned(),
        (ConfigFile::Local, table) => format!(".holconfig.toml {table}"),
        (ConfigFile::Manifest, "") => "manifest".to_owned(),
        (ConfigFile::Manifest, table) => table.to_owned(),
    };
    format!("unknown field in {table}: {key}")
}

fn wrong_type(key: &str, path: &str, expected: &str) -> String {
    match expected {
        "a sequence" => format!("{key} must be a string array"),
        "a boolean" => format!("{key} must be a boolean"),
        "i64" => format!("{key} must be an integer"),
        "a string" => format!("{key} must be a string"),
        "a map" => format!("{path} must be a table"),
        value if value.starts_with("struct ") => format!("{path} must be a table"),
        _ => format!("{path}: expected {expected}"),
    }
}

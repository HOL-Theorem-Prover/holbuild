use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context as _, Result, bail};
use holbuild_core::{
    ActionSpec, BatchAction, ReleaseVersion, SpecDirective, SpecFile, SpecFileRole, SpecIdentity,
    SpecOption, SpecTheory, SpecToolchain, file_sha256, sha256_hex,
};

use super::Options;
use crate::project::GitDependency;
use crate::sources::Kind;
use crate::theory_specs::{SpecDependencies, check_remote, label, source_path, take_file};

use super::selection::{Context, Library, Selection};
use crate::toolchain::Toolchain;

pub(super) struct RunSpec {
    pub(super) action: BatchAction,
    pub(super) text: String,
    pub(super) context: String,
    pub(super) files: BTreeMap<String, PathBuf>,
    pub(super) theories: Vec<SpecTheory>,
}

pub(super) struct Input {
    pub(super) path: PathBuf,
    pub(super) file: SpecFile,
}

pub(super) struct RunInputs {
    pub(super) script: Input,
    pub(super) support: Vec<Input>,
}

impl RunInputs {
    pub(super) fn read(options: &Options) -> Result<Self> {
        let script = absolute_file("script", &options.script)?;
        let dir = script.parent().expect("an absolute file has a parent");
        let mut support = Vec::new();
        for path in &options.support {
            let absolute = absolute_file("support file", path)?;
            let relative = absolute.strip_prefix(dir).map_err(|_| {
                anyhow::anyhow!(
                    "run-action: support file {} is not under the script's directory {}",
                    path.display(),
                    dir.display()
                )
            })?;
            let relative = relative.to_string_lossy().into_owned();
            token("support file", &relative)?;
            support.push(Input::read(&absolute, relative)?);
        }
        support.sort_by(|left, right| left.file.path.cmp(&right.file.path));
        if support
            .windows(2)
            .any(|pair| pair[0].file.path == pair[1].file.path)
        {
            bail!("run-action: a --support file is given twice");
        }
        Ok(Self {
            script: Input::read(&script, String::new())?,
            support,
        })
    }

    pub(super) fn specs(
        &self,
        tc: &Toolchain,
        hol: &GitDependency,
        options: &Options,
        selection: &Selection,
        dependencies: &SpecDependencies<'_>,
    ) -> Result<Vec<RunSpec>> {
        RunRequest {
            inputs: self,
            options,
            dependencies,
            libraries: &selection.libraries,
            toolchain: &tc.action_key,
            runtime: crate::runtime::action_identity()?,
            hol,
        }
        .specs(&selection.contexts)
    }

    fn directives(
        &self,
        outputs: &[String],
        loads: Vec<String>,
        timeout: Option<u64>,
    ) -> Vec<SpecDirective> {
        let mut lines = vec![SpecDirective::Script {
            sha256: self.script.file.sha256.clone(),
            size: self.script.file.size,
        }];
        lines.extend(
            self.support
                .iter()
                .map(|input| SpecDirective::File(SpecFileRole::Support, input.file.clone())),
        );
        lines.extend(loads.into_iter().map(SpecDirective::RunLoad));
        lines.extend(outputs.iter().cloned().map(SpecDirective::RunOutput));
        if let Some(timeout) = timeout {
            lines.push(SpecDirective::Option(SpecOption::RunTimeout(timeout)));
        }
        lines
    }

    pub(super) fn files(&self) -> impl Iterator<Item = &Input> {
        std::iter::once(&self.script).chain(&self.support)
    }
}

struct RunRequest<'a> {
    inputs: &'a RunInputs,
    options: &'a Options,
    dependencies: &'a SpecDependencies<'a>,
    libraries: &'a [Library],
    toolchain: &'a str,
    runtime: String,
    hol: &'a GitDependency,
}

impl RunRequest<'_> {
    fn specs(&self, contexts: &[Context]) -> Result<Vec<RunSpec>> {
        let mut seen = BTreeSet::new();
        let closure = self
            .libraries
            .iter()
            .flat_map(|library| match library {
                Library::Hol(_) => Vec::new(),
                Library::Project(index) => {
                    let plan = self.dependencies.plan;
                    let mut deps = plan.dependency_order(&plan.nodes[*index]);
                    deps.push(*index);
                    deps
                }
            })
            .filter(|index| seen.insert(*index))
            .collect::<Vec<_>>();
        contexts
            .iter()
            .map(|context| self.spec(context, &closure))
            .collect()
    }

    fn spec(&self, context: &Context, closure: &[usize]) -> Result<RunSpec> {
        let plan = self.dependencies.plan;
        let name = context.label(plan);
        token("name", &name)?;
        let mut files = BTreeMap::new();
        let staged = self.context(context, &name, closure, &mut files)?;
        let text = self.key_text(&staged);
        let run_key = sha256_hex(&text);
        let mut directives = staged.directives;
        directives.extend(
            self.inputs.directives(
                &self.options.outputs,
                self.libraries
                    .iter()
                    .map(|load| match load {
                        Library::Hol(lib) => format!("HOLLIB:{lib}"),
                        Library::Project(index) => label(plan.nodes[*index].source),
                    })
                    .collect(),
                self.options.timeout,
            ),
        );
        let text = ActionSpec {
            version: ReleaseVersion::CURRENT,
            runtime: self.runtime.clone(),
            toolchain: SpecToolchain {
                git: self.hol.git.clone(),
                rev: self.hol.rev.clone(),
                kernel: "stdknl".to_owned(),
            },
            identity: SpecIdentity::Run {
                run_key: run_key.clone(),
            },
            directives,
            key_text: text,
        }
        .to_string();
        let action = BatchAction::new(run_key, sha256_hex(&text), name);
        Ok(RunSpec {
            action,
            text,
            context: staged.key,
            files,
            theories: staged.theories,
        })
    }

    fn key_text(&self, content: &ContextContent) -> String {
        let mut lines = vec![
            "holbuild-run-v1".to_owned(),
            format!("toolchain={}", self.toolchain),
            format!("context={}", content.key),
        ];
        if content.has_extra_inputs {
            lines.push("context-input-layout=package-v1".to_owned());
        }
        lines.push(format!("script={}", self.inputs.script.file.sha256));
        lines.extend(
            self.inputs
                .support
                .iter()
                .map(|input| format!("support={}@{}", input.file.path, input.file.sha256)),
        );
        lines.extend(self.libraries.iter().map(|library| match library {
            Library::Hol(name) => format!("load={name}"),
            Library::Project(index) => {
                let source = self.dependencies.plan.nodes[*index].source;
                if source.package.name == "hol" {
                    format!("load={}", source.logical)
                } else {
                    format!("load={}@{}", label(source), self.dependencies.keys[*index])
                }
            }
        }));
        lines.extend(
            self.options
                .outputs
                .iter()
                .map(|name| format!("output={name}")),
        );
        crate::kv::render(&lines)
    }

    fn context(
        &self,
        context: &Context,
        name: &str,
        closure: &[usize],
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<ContextContent> {
        let Context::Project(index) = context else {
            let mut directives = vec![SpecDirective::HolContext(name.to_owned())];
            directives.extend(self.dependencies.dependencies(closure, files)?.directives());
            let theories = self.theory_scripts(closure.iter().copied(), &mut directives, files)?;
            return Ok(ContextContent {
                key: name.to_owned(),
                has_extra_inputs: false,
                directives,
                theories,
            });
        };
        let node = &self.dependencies.plan.nodes[*index];
        check_remote(node).map_err(|error| {
            anyhow::anyhow!(
                "{}",
                error.to_string().replacen("action-spec:", "run-action:", 1)
            )
        })?;
        let deps = self.dependencies.plan.dependency_order(node);
        let extras = closure
            .iter()
            .copied()
            .filter(|candidate| candidate != index && !deps.contains(candidate))
            .collect::<Vec<_>>();
        let mut lines = self.dependencies.dependencies(&deps, files)?;
        lines.append(self.dependencies.dependencies(&extras, files)?);
        lines.order(node.source);
        let descriptor = self.dependencies.theory_dep(*index)?;
        let key = format!("{name}@{}", descriptor.key);
        let mut directives = vec![SpecDirective::TheoryContext(descriptor)];
        directives.extend(lines.directives());
        directives.extend(self.dependencies.loads(node, false)?);
        let theories = self.theory_scripts(
            std::iter::once(*index).chain(deps).chain(extras),
            &mut directives,
            files,
        )?;
        let mut seen = BTreeMap::new();
        for input in &node.staged_inputs {
            let relative = input
                .relative
                .as_ref()
                .context("extra input outside its package root")?;
            let path = format!(
                ".holbuild/action-src/{}/{}",
                node.source.package.name,
                relative.display()
            );
            let file = take_file(&input.from, &path, files)?;
            if file.sha256 != input.sha256 {
                bail!(
                    "extra input changed since the build was planned: {}",
                    input.from.display()
                );
            }
            if let Some(previous) = seen.insert(file.path.clone(), file.sha256.clone()) {
                if previous != file.sha256 {
                    bail!("run-action: conflicting extra inputs for {name}");
                }
            } else {
                directives.push(SpecDirective::File(SpecFileRole::Input, file));
            }
        }
        let has_extra_inputs = node.extra_lines.iter().any(|line| {
            line.starts_with("extra_dep_decl=") || line.starts_with("source_extra_dep_decl=")
        });
        Ok(ContextContent {
            key,
            has_extra_inputs,
            directives,
            theories,
        })
    }

    fn theory_scripts(
        &self,
        indices: impl IntoIterator<Item = usize>,
        directives: &mut Vec<SpecDirective>,
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<Vec<SpecTheory>> {
        let plan = self.dependencies.plan;
        let mut theories = Vec::new();
        for index in indices {
            let node = &plan.nodes[index];
            if node.source.kind == Kind::TheoryScript {
                let file = take_file(&node.source.path, &source_path(node.source), files)?;
                if file.sha256 != node.source_hash() {
                    bail!(
                        "theory script changed since the build was planned: {}",
                        node.source.path.display()
                    );
                }
                directives.push(SpecDirective::File(SpecFileRole::Script, file));
                theories.push(self.dependencies.theory_dep(index)?);
            }
        }
        Ok(theories)
    }
}

struct ContextContent {
    key: String,
    has_extra_inputs: bool,
    directives: Vec<SpecDirective>,
    theories: Vec<SpecTheory>,
}

impl Input {
    fn read(path: &Path, name: String) -> Result<Self> {
        Ok(Self {
            path: path.to_path_buf(),
            file: SpecFile {
                path: name,
                sha256: file_sha256(path)?,
                size: fs::metadata(path)?.len(),
            },
        })
    }
}

fn token(kind: &str, text: &str) -> Result<()> {
    if text.is_empty() || text.chars().any(|c| c.is_whitespace() || c.is_control()) {
        bail!("run-action: {kind} {text:?} is empty or contains whitespace");
    }
    Ok(())
}

fn absolute_file(kind: &str, path: &Path) -> Result<PathBuf> {
    let absolute = std::path::absolute(path)?;
    let mut normalized = PathBuf::new();
    for component in absolute.components() {
        if component == Component::ParentDir {
            if normalized.parent().is_some() {
                normalized.pop();
            }
        } else {
            normalized.push(component.as_os_str());
        }
    }
    if !normalized.is_file() {
        bail!("run-action: no {kind} {}", path.display());
    }
    normalized
        .to_str()
        .context("run-action: path is not UTF-8")?;
    Ok(normalized)
}

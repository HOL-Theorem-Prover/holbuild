use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context as _, Result, bail};
use holbuild_core::{
    ActionSpec, BatchAction, ReleaseVersion, SpecDirective, SpecFile, SpecFileRole, SpecIdentity,
    SpecOption, SpecTheory, file_sha256, sha256_hex,
};

use super::Options;
use crate::project::GitDependency;
use crate::sources::Kind;
use crate::theory_specs::{
    ExportHashes, SpecDependencies, check_remote, label, source_path, spec_toolchain,
};

use super::selection::{Context, Library, Selection};
use crate::toolchain::Toolchain;

pub(super) struct RunSpec {
    pub(super) action: BatchAction,
    pub(super) text: String,
    pub(super) files: BTreeMap<String, PathBuf>,
}

pub(super) struct RunTarget<'a> {
    pub(super) name: String,
    pub(super) key: String,
    pub(super) context: String,
    selector: &'a Context,
    key_text: String,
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

    pub(super) fn request<'a>(
        &'a self,
        tc: &'a Toolchain,
        hol: &'a GitDependency,
        options: &'a Options,
        selection: &'a Selection,
        dependencies: &'a SpecDependencies<'a>,
    ) -> RunRequest<'a> {
        RunRequest {
            inputs: self,
            options,
            dependencies,
            libraries: &selection.libraries,
            toolchain: &tc.action_key,
            hol,
        }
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

pub(super) struct RunRequest<'a> {
    pub(super) inputs: &'a RunInputs,
    options: &'a Options,
    dependencies: &'a SpecDependencies<'a>,
    libraries: &'a [Library],
    toolchain: &'a str,
    hol: &'a GitDependency,
}

impl RunRequest<'_> {
    pub(super) fn targets<'a>(&self, contexts: &'a [Context]) -> Result<Vec<RunTarget<'a>>> {
        contexts
            .iter()
            .map(|selector| {
                let plan = self.dependencies.plan;
                let name = selector.label(plan);
                token("name", &name)?;
                let (context, extra) = match selector {
                    Context::Hol(_) => (name.clone(), false),
                    Context::Project(index) => {
                        let node = &plan.nodes[*index];
                        let extra = node.extra_lines.iter().any(|line| {
                            line.starts_with("extra_dep_decl=")
                                || line.starts_with("source_extra_dep_decl=")
                        });
                        (format!("{name}@{}", self.dependencies.keys[*index]), extra)
                    }
                };
                let key_text = self.key_text(&context, extra);
                let key = sha256_hex(&key_text);
                Ok(RunTarget {
                    name,
                    key,
                    context,
                    selector,
                    key_text,
                })
            })
            .collect()
    }

    pub(super) fn specs(&self, targets: &[&RunTarget<'_>]) -> Result<Vec<RunSpec>> {
        let closure = self.library_closure();
        let runtime = crate::runtime::action_identity()?;
        let mut hashes = ExportHashes::default();
        targets
            .iter()
            .map(|target| self.spec(target, &closure, &runtime, &mut hashes))
            .collect()
    }

    pub(super) fn needed(&self, target: &RunTarget<'_>) -> Result<Vec<SpecTheory>> {
        let plan = self.dependencies.plan;
        let mut needed = Vec::new();
        if let Context::Project(index) = target.selector {
            check_remote(&plan.nodes[*index]).map_err(|error| {
                anyhow::anyhow!(
                    "{}",
                    error.to_string().replacen("action-spec:", "run-action:", 1)
                )
            })?;
            needed.push(*index);
            needed.extend(plan.dependency_order(&plan.nodes[*index]));
        }
        let mut seen: BTreeSet<_> = needed.iter().copied().collect();
        needed.extend(
            self.library_closure()
                .into_iter()
                .filter(|index| seen.insert(*index)),
        );
        needed
            .into_iter()
            .filter(|index| plan.nodes[*index].source.kind == Kind::TheoryScript)
            .map(|index| self.dependencies.theory_dep(index))
            .collect()
    }

    fn library_closure(&self) -> Vec<usize> {
        let mut seen = BTreeSet::new();
        self.libraries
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
            .collect()
    }

    fn spec(
        &self,
        target: &RunTarget<'_>,
        closure: &[usize],
        runtime: &str,
        hashes: &mut ExportHashes,
    ) -> Result<RunSpec> {
        let plan = self.dependencies.plan;
        let mut files = BTreeMap::new();
        let mut directives =
            self.context(target.selector, &target.name, closure, &mut files, hashes)?;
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
            runtime: runtime.to_owned(),
            toolchain: spec_toolchain(self.hol),
            identity: SpecIdentity::Run {
                run_key: target.key.clone(),
            },
            directives,
            key_text: target.key_text.clone(),
        }
        .to_string();
        let action = BatchAction::new(target.key.clone(), sha256_hex(&text), target.name.clone());
        Ok(RunSpec {
            action,
            text,
            files,
        })
    }

    fn key_text(&self, context: &str, has_extra_inputs: bool) -> String {
        let mut lines = vec![
            "holbuild-run-v1".to_owned(),
            format!("toolchain={}", self.toolchain),
            format!("context={context}"),
        ];
        if has_extra_inputs {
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
        hashes: &mut ExportHashes,
    ) -> Result<Vec<SpecDirective>> {
        let Context::Project(index) = context else {
            let mut directives = vec![SpecDirective::HolContext(name.to_owned())];
            directives.extend(
                self.dependencies
                    .dependencies(closure, files, hashes)?
                    .directives(),
            );
            self.theory_scripts(closure.iter().copied(), &mut directives, files, hashes)?;
            return Ok(directives);
        };
        let node = &self.dependencies.plan.nodes[*index];
        let deps = self.dependencies.plan.dependency_order(node);
        let extras = closure
            .iter()
            .copied()
            .filter(|candidate| candidate != index && !deps.contains(candidate))
            .collect::<Vec<_>>();
        let mut lines = self.dependencies.dependencies(&deps, files, hashes)?;
        lines.append(self.dependencies.dependencies(&extras, files, hashes)?);
        lines.order(node.source);
        let descriptor = self.dependencies.theory_dep(*index)?;
        let mut directives = vec![SpecDirective::TheoryContext(descriptor)];
        directives.extend(lines.directives());
        directives.extend(self.dependencies.loads(node, false)?);
        self.theory_scripts(
            std::iter::once(*index).chain(deps).chain(extras),
            &mut directives,
            files,
            hashes,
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
            let file = hashes.take_file(&input.from, &path, files)?;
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
        Ok(directives)
    }

    fn theory_scripts(
        &self,
        indices: impl IntoIterator<Item = usize>,
        directives: &mut Vec<SpecDirective>,
        files: &mut BTreeMap<String, PathBuf>,
        hashes: &mut ExportHashes,
    ) -> Result<()> {
        let plan = self.dependencies.plan;
        for index in indices {
            let node = &plan.nodes[index];
            if node.source.kind == Kind::TheoryScript {
                let file = hashes.take_file(&node.source.path, &source_path(node.source), files)?;
                if file.sha256 != node.source_hash() {
                    bail!(
                        "theory script changed since the build was planned: {}",
                        node.source.path.display()
                    );
                }
                directives.push(SpecDirective::File(SpecFileRole::Script, file));
            }
        }
        Ok(())
    }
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

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::{
    ActionSpec, BatchAction, ReleaseVersion, SpecDirective, SpecFile, SpecFileRole, SpecIdentity,
    SpecOption, SpecToolchain, file_sha256, sha256_hex,
};

use super::Options;
use crate::project::GitDependency;
use crate::toolchain::Toolchain;

pub(super) struct RunSpec {
    pub(super) action: BatchAction,
    pub(super) text: String,
}

pub(super) struct Input {
    pub(super) path: PathBuf,
    pub(super) file: SpecFile,
}

pub(super) struct RunInputs {
    pub(super) script: Input,
    pub(super) support: Vec<Input>,
    loads: Vec<String>,
}

impl RunInputs {
    pub(super) fn read(options: &Options, sigobj: &Path) -> Result<Self> {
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
        let loads = options
            .loads
            .iter()
            .map(|name| {
                if name.contains(['/', ':']) || !sigobj.join(format!("{name}.uo")).exists() {
                    bail!("run-action: {name} is not a library of the project");
                }
                token("library", name)?;
                Ok(name.clone())
            })
            .collect::<Result<_>>()?;
        Ok(Self {
            script: Input::read(&script, String::new())?,
            support,
            loads,
        })
    }

    pub(super) fn specs(
        &self,
        tc: &Toolchain,
        hol: &GitDependency,
        options: &Options,
    ) -> Result<Vec<RunSpec>> {
        let contexts = contexts(&tc.holdir.join("sigobj"), &options.targets)?;
        let runtime = crate::runtime::action_identity()?;
        contexts
            .into_iter()
            .map(|theory| {
                let name = format!("HOL:{theory}");
                let text = self.key_text(&tc.action_key, &name, &options.outputs)?;
                let run_key = sha256_hex(&text);
                let spec = ActionSpec {
                    version: ReleaseVersion::CURRENT,
                    runtime: runtime.clone(),
                    toolchain: SpecToolchain {
                        git: hol.git.clone(),
                        rev: hol.rev.clone(),
                        kernel: "stdknl".to_owned(),
                    },
                    identity: SpecIdentity::Run {
                        run_key: run_key.clone(),
                    },
                    directives: self.directives(&name, &options.outputs, options.timeout),
                    key_text: text,
                };
                let text = spec.to_string();
                let action = BatchAction::new(run_key, sha256_hex(&text), name);
                Ok(RunSpec { action, text })
            })
            .collect()
    }

    fn key_text(&self, toolchain: &str, name: &str, outputs: &[String]) -> Result<String> {
        let mut text = format!(
            "holbuild-run-v1\ntoolchain={toolchain}\ncontext={name}\nscript={}\n",
            self.script.file.sha256
        );
        for input in &self.support {
            writeln!(text, "support={}@{}", input.file.path, input.file.sha256)?;
        }
        for lib in &self.loads {
            writeln!(text, "load={lib}")?;
        }
        for name in outputs {
            writeln!(text, "output={name}")?;
        }
        Ok(text)
    }

    fn directives(
        &self,
        name: &str,
        outputs: &[String],
        timeout: Option<u64>,
    ) -> Vec<SpecDirective> {
        let mut lines = vec![
            SpecDirective::HolContext(name.to_owned()),
            SpecDirective::Script {
                sha256: self.script.file.sha256.clone(),
                size: self.script.file.size,
            },
        ];
        lines.extend(
            self.support
                .iter()
                .map(|input| SpecDirective::File(SpecFileRole::Support, input.file.clone())),
        );
        lines.extend(
            self.loads
                .iter()
                .map(|load| SpecDirective::RunLoad(format!("HOLLIB:{load}"))),
        );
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

fn contexts(sigobj: &Path, targets: &[String]) -> Result<Vec<String>> {
    let mut contexts = Vec::new();
    for target in targets {
        token("name", target)?;
        if target == "hol:*" {
            let mut theories = fs::read_dir(sigobj)?
                .filter_map(|entry| {
                    entry
                        .ok()
                        .and_then(|entry| entry.file_name().into_string().ok())
                })
                .filter_map(|name| {
                    name.strip_suffix(".uo")
                        .filter(|name| theory_name(name))
                        .map(str::to_owned)
                })
                .collect::<Vec<_>>();
            theories.sort_unstable();
            contexts.extend(theories);
        } else if let Some(theory) = target.strip_prefix("hol:") {
            let logical = if theory_name(theory) {
                theory.to_owned()
            } else {
                format!("{theory}Theory")
            };
            if theory.is_empty()
                || theory.contains(['/', ':', '\\'])
                || !sigobj.join(format!("{logical}.uo")).exists()
            {
                bail!("run-action: {target} is not a theory of the project");
            }
            contexts.push(logical);
        } else {
            bail!("run-action: {target} is not a theory of the project");
        }
    }
    let mut seen = BTreeSet::new();
    contexts.retain(|name| seen.insert(name.clone()));
    Ok(contexts)
}

fn theory_name(name: &str) -> bool {
    name.len() > "Theory".len() && name.ends_with("Theory")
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

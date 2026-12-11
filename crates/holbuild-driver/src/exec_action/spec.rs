use std::collections::BTreeSet;

use anyhow::Result;
use holbuild_core::{
    ActionSpec, ReleaseVersion, SpecDirective, SpecFile, SpecFileRole, SpecIdentity, SpecOption,
    SpecTheory, sha256_hex,
};

use crate::kv;
use crate::run_action::output_name;

use super::path::{hex_digest, object, qualified, safe_relative};
use super::reject;

pub(super) const SCRIPT_NAME: &str = "holbuild-run-script.sml";

pub(super) struct RunPlan<'a> {
    pub(super) context: &'a str,
    pub(super) theory: RunContext<'a>,
    pub(super) toolchain_key: &'a str,
    pub(super) dependencies: Vec<&'a SpecTheory>,
    pub(super) files: Vec<&'a SpecDirective>,
    pub(super) staged: Vec<&'a SpecFile>,
    pub(super) context_source: Option<&'a SpecFile>,
    pub(super) context_key: &'a str,
    pub(super) script: SpecFile,
    pub(super) support: Vec<&'a SpecFile>,
    pub(super) loads: Vec<&'a str>,
    pub(super) outputs: Vec<&'a str>,
    pub(super) timeout: Option<u64>,
}

#[derive(Clone, Copy)]
pub(super) enum RunContext<'a> {
    Hol(&'a str),
    Project(&'a SpecTheory),
}

impl<'a> RunPlan<'a> {
    pub(super) fn read(spec: &'a ActionSpec, run_key: &str) -> Result<Self> {
        let fields = RunFields::read(&spec.directives)?;
        let theory = fields
            .context
            .ok_or_else(|| reject("spec has no context"))?;
        let (context, context_key) = match theory {
            RunContext::Hol(context) => (context, single(&spec.key_text, "toolchain")?),
            RunContext::Project(dep) => (dep.target.as_str(), dep.key.as_str()),
        };
        let mut dependencies = fields.dependencies;
        if let RunContext::Project(dep) = theory {
            dependencies.push(dep);
        }
        let script = fields.script.ok_or_else(|| reject("spec has no script"))?;
        let plan = Self {
            context,
            theory,
            context_key,
            toolchain_key: single(&spec.key_text, "toolchain")?,
            dependencies,
            files: fields.files,
            staged: fields.staged,
            context_source: fields.context_source,
            script,
            support: fields.support,
            loads: fields.loads,
            outputs: fields.outputs,
            timeout: fields.timeout,
        };
        plan.verify_text(&spec.key_text, run_key)?;
        Ok(plan)
    }

    fn verify_text(&self, text: &str, run_key: &str) -> Result<()> {
        check(
            sha256_hex(text) == run_key,
            "the run text does not hash to run-key",
        )?;
        check(
            text.starts_with("holbuild-run-v1\n"),
            "the run text is not a holbuild-run-v1 text",
        )?;
        let context = match self.theory {
            RunContext::Hol(_) => self.context.to_owned(),
            RunContext::Project(dep) => format!("{}@{}", self.context, dep.key),
        };
        check(
            single(text, "context")? == context,
            "the run text names another context",
        )?;
        check(
            single(text, "script")? == self.script.sha256,
            "the script's SHA-256 does not match the run text",
        )?;
        let support: BTreeSet<_> = self
            .support
            .iter()
            .map(|file| format!("{}@{}", file.path, file.sha256))
            .collect();
        let support_keys: Vec<_> = kv::values(text, "support").map(str::to_owned).collect();
        check(
            support_keys.len() == support.len()
                && support_keys.into_iter().collect::<BTreeSet<_>>() == support,
            "the support files do not match the run text",
        )?;
        let mut output_keys: Vec<_> = kv::values(text, "output").collect();
        output_keys.sort_unstable();
        check(
            output_keys == self.outputs,
            "the outputs do not match the run text",
        )?;
        check(
            kv::values(text, "load").count() == self.loads.len()
                && kv::values(text, "load")
                    .zip(&self.loads)
                    .all(|(value, load)| {
                        if let Some(name) = load
                            .strip_prefix("HOLLIB:")
                            .or_else(|| load.strip_prefix("hol:"))
                        {
                            value == name
                        } else {
                            value
                                .strip_prefix(load)
                                .and_then(|key| key.strip_prefix('@'))
                                .is_some_and(hex_digest)
                        }
                    }),
            "the run-loads do not match the run text",
        )
    }
}

#[derive(Default)]
struct RunFields<'a> {
    context: Option<RunContext<'a>>,
    dependencies: Vec<&'a SpecTheory>,
    files: Vec<&'a SpecDirective>,
    staged: Vec<&'a SpecFile>,
    context_source: Option<&'a SpecFile>,
    script: Option<SpecFile>,
    support: Vec<&'a SpecFile>,
    loads: Vec<&'a str>,
    outputs: Vec<&'a str>,
    timeout: Option<u64>,
}

impl<'a> RunFields<'a> {
    fn read(directives: &'a [SpecDirective]) -> Result<Self> {
        let mut fields = Self::default();
        for directive in directives {
            match directive {
                SpecDirective::HolContext(context) => {
                    let theory = context
                        .strip_prefix("HOL:")
                        .filter(|name| logical_name(name));
                    check(theory.is_some(), "a toolchain context has no HOL: name")?;
                    set(&mut fields.context, RunContext::Hol(context), "context")?;
                }
                SpecDirective::TheoryContext(dependency) => {
                    verify_dependency(dependency)?;
                    set(
                        &mut fields.context,
                        RunContext::Project(dependency),
                        "context",
                    )?;
                }
                SpecDirective::Theory(dependency) => {
                    verify_dependency(dependency)?;
                    fields.dependencies.push(dependency);
                }
                SpecDirective::File(
                    role @ (SpecFileRole::Input | SpecFileRole::Script | SpecFileRole::Library),
                    file,
                ) => fields.source_file(*role, file)?,
                SpecDirective::Library {
                    target,
                    stem,
                    loads,
                    ..
                } => {
                    qualified(target)?;
                    object(stem)?;
                    loads.iter().try_for_each(|load| safe_relative(load))?;
                    fields.files.push(directive);
                }
                SpecDirective::Order { target, .. } => {
                    qualified(target)?;
                    fields.files.push(directive);
                }
                SpecDirective::Load(kind, name) => match kind {
                    holbuild_core::SpecLoad::Object => object(name)?,
                    _ => safe_relative(name)?,
                },
                SpecDirective::Script { sha256, size } => {
                    check(hex_digest(sha256), "a file's SHA-256 is malformed")?;
                    set(
                        &mut fields.script,
                        SpecFile {
                            path: SCRIPT_NAME.to_owned(),
                            sha256: sha256.clone(),
                            size: *size,
                        },
                        "script",
                    )?;
                }
                SpecDirective::File(SpecFileRole::Support, file) => fields.support.push(file),
                SpecDirective::RunLoad(name) => fields.loads.push(name),
                SpecDirective::RunOutput(name) => fields.outputs.push(name),
                SpecDirective::Option(SpecOption::RunTimeout(seconds)) => {
                    set(&mut fields.timeout, *seconds, "timeout")?;
                }
                _ => {
                    return Err(reject("a run spec contains a theory directive"));
                }
            }
        }
        fields.validate(directives)?;
        Ok(fields)
    }

    fn source_file(&mut self, role: SpecFileRole, file: &'a SpecFile) -> Result<()> {
        check(
            file.path
                .strip_prefix(".holbuild/action-src/")
                .is_some_and(|path| path.contains('/') && safe_relative(path).is_ok()),
            "a file is not a canonical action-src path",
        )?;
        check(hex_digest(&file.sha256), "a file's SHA-256 is malformed")?;
        self.staged.push(file);
        if role == SpecFileRole::Script && self.context_source.is_none() {
            self.context_source = Some(file);
        }
        Ok(())
    }

    fn validate(&mut self, directives: &[SpecDirective]) -> Result<()> {
        let mut inputs = BTreeSet::new();
        for directive in directives {
            if let SpecDirective::File(SpecFileRole::Input, file) = directive {
                check(inputs.insert(&file.path), "duplicate input paths")?;
            }
        }
        let mut paths = BTreeSet::new();
        for file in &self.support {
            safe_relative(&file.path)?;
            check(hex_digest(&file.sha256), "a file's SHA-256 is malformed")?;
            check(paths.insert(file.path.as_str()), "duplicate support paths")?;
            check(
                file.path != SCRIPT_NAME,
                format!("a support file is named {SCRIPT_NAME}"),
            )?;
        }
        let mut staged = std::collections::BTreeMap::new();
        for file in &self.staged {
            if let Some(previous) = staged.insert(&file.path, &file.sha256) {
                check(
                    previous == &file.sha256,
                    format!("conflicting files at {}", file.path),
                )?;
            }
        }
        check(self.loads.iter().all(|load| {
            load.strip_prefix("HOLLIB:").is_some_and(logical_name)
                || self.files.iter().any(|line| matches!(line, SpecDirective::Library { target, .. } if target == *load))
        }), "a run-load names no library of the spec")?;
        self.outputs.sort_unstable();
        check(
            !self.outputs.is_empty()
                && self.outputs.iter().all(|name| output_name(name).is_ok())
                && self.outputs.windows(2).all(|pair| pair[0] != pair[1]),
            "the outputs are not distinct names a script can write",
        )
    }
}

fn verify_dependency(dependency: &SpecTheory) -> Result<()> {
    qualified(&dependency.target)?;
    object(&dependency.stem)?;
    check(
        hex_digest(&dependency.key),
        "a dependency's key is not a SHA-256",
    )
}

pub(super) fn validate(spec: &ActionSpec) -> Result<()> {
    check(
        spec.version == ReleaseVersion::CURRENT,
        format!(
            "spec is for holbuild {}, this is {}",
            spec.version,
            ReleaseVersion::CURRENT
        ),
    )?;
    check(
        spec.runtime == crate::runtime::action_identity()?,
        "spec is for different holbuild runtime sources",
    )?;
    check(
        spec.toolchain.kernel == "stdknl",
        "spec is for a tracing kernel",
    )
}

pub(super) fn key(spec: &ActionSpec) -> &str {
    match &spec.identity {
        SpecIdentity::Theory { input_key, .. } => input_key,
        SpecIdentity::Run { run_key } => run_key,
    }
}

fn logical_name(name: &str) -> bool {
    name.as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphanumeric)
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\''))
}

fn set<T>(field: &mut Option<T>, value: T, label: &str) -> Result<()> {
    check(
        field.replace(value).is_none(),
        format!("spec has more than one {label}"),
    )
}

fn single<'a>(text: &'a str, field: &'a str) -> Result<&'a str> {
    let mut values = kv::values(text, field);
    if let Some(value) = values.next()
        && values.next().is_none()
    {
        return Ok(value);
    }
    Err(reject(format!("the run text has no single {field} line")))
}

fn check(ok: bool, message: impl Into<String>) -> Result<()> {
    if !ok {
        return Err(reject(message));
    }
    Ok(())
}

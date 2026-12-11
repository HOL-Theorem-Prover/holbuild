use std::collections::BTreeSet;
use std::path::{Component, Path};

use anyhow::Result;
use holbuild_core::{
    ActionSpec, ReleaseVersion, SpecDirective, SpecFile, SpecFileRole, SpecIdentity, SpecOption,
    sha256_hex,
};

use crate::kv;
use crate::run_action::output_name;

use super::reject;

pub(super) const SCRIPT_NAME: &str = "holbuild-run-script.sml";

pub(super) struct RunPlan<'a> {
    pub(super) context: &'a str,
    pub(super) theory: &'a str,
    pub(super) context_key: &'a str,
    pub(super) script: SpecFile,
    pub(super) support: Vec<&'a SpecFile>,
    pub(super) loads: Vec<&'a str>,
    pub(super) outputs: Vec<&'a str>,
    pub(super) timeout: Option<u64>,
}

impl<'a> RunPlan<'a> {
    pub(super) fn read(spec: &'a ActionSpec, run_key: &str) -> Result<Self> {
        let fields = RunFields::read(&spec.directives)?;
        let context = fields
            .context
            .ok_or_else(|| reject("spec has no context"))?;
        let theory = context
            .strip_prefix("HOL:")
            .filter(|name| logical_name(name))
            .ok_or_else(|| reject("a toolchain context has no HOL: name"))?;
        let script = fields.script.ok_or_else(|| reject("spec has no script"))?;
        let plan = Self {
            context,
            theory,
            context_key: single(&spec.key_text, "toolchain")?,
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
        check(
            single(text, "context")? == self.context,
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
            kv::values(text, "load").eq(self.loads.iter().copied()),
            "the run-loads do not match the run text",
        )
    }
}

#[derive(Default)]
struct RunFields<'a> {
    context: Option<&'a str>,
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
                    set(&mut fields.context, context.as_str(), "context")?;
                }
                SpecDirective::Script { sha256, size } => set(
                    &mut fields.script,
                    SpecFile {
                        path: SCRIPT_NAME.to_owned(),
                        sha256: sha256.clone(),
                        size: *size,
                    },
                    "script",
                )?,
                SpecDirective::File(SpecFileRole::Support, file) => fields.support.push(file),
                SpecDirective::RunLoad(name) => {
                    let library = name
                        .strip_prefix("HOLLIB:")
                        .or_else(|| name.strip_prefix("hol:"))
                        .filter(|name| logical_name(name))
                        .ok_or_else(|| reject("a run-load names no library of the spec"))?;
                    fields.loads.push(library);
                }
                SpecDirective::RunOutput(name) => fields.outputs.push(name),
                SpecDirective::Option(SpecOption::RunTimeout(seconds)) => {
                    set(&mut fields.timeout, *seconds, "timeout")?;
                }
                _ => {
                    return Err(reject(
                        "exec-action: project run contexts are not supported by this build yet",
                    ));
                }
            }
        }
        fields.validate()?;
        Ok(fields)
    }

    fn validate(&mut self) -> Result<()> {
        let mut paths = BTreeSet::new();
        for file in &self.support {
            let path = Path::new(&file.path);
            let canonical: std::path::PathBuf = path.components().collect();
            let safe = path
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
                && !file.path.is_empty()
                && canonical.as_os_str() == path.as_os_str();
            if !safe {
                return Err(reject(format!("path {} leaves the action root", file.path)));
            }
            check(paths.insert(file.path.as_str()), "duplicate support paths")?;
            check(
                file.path != SCRIPT_NAME,
                format!("a support file is named {SCRIPT_NAME}"),
            )?;
        }
        self.outputs.sort_unstable();
        check(
            !self.outputs.is_empty()
                && self.outputs.iter().all(|name| output_name(name).is_ok())
                && self.outputs.windows(2).all(|pair| pair[0] != pair[1]),
            "the outputs are not distinct names a script can write",
        )
    }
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

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use anyhow::Result;
use holbuild_core::{
    ActionSpec, SpecDirective, SpecFile, SpecFileRole, SpecIdentity, SpecLoad, SpecOption,
    SpecOutput, SpecTheory, sha256_hex,
};

use crate::kv;

use super::super::path::{hex_digest, object, qualified, safe_relative};
use super::reject;

pub(super) struct TheorySpec<'a> {
    pub(super) key: &'a str,
    pub(super) deps_key: &'a str,
    pub(super) target: &'a str,
    pub(super) package: &'a str,
    pub(super) logical: &'a str,
    pub(super) source: &'a SpecFile,
    pub(super) source_name: Option<&'a str>,
    pub(super) stem: &'a str,
    pub(super) deps: Vec<&'a SpecTheory>,
    pub(super) files: Vec<&'a SpecDirective>,
    pub(super) extra_outputs: Vec<&'a str>,
    pub(super) policies: Vec<&'a SpecOption>,
}

impl<'a> TheorySpec<'a> {
    pub(super) fn read(action: &'a ActionSpec, bundle: &'a [SpecDirective]) -> Result<Self> {
        let SpecIdentity::Theory {
            input_key,
            action_text_sha256,
            deps_key,
        } = &action.identity
        else {
            return Err(reject("expected a theory action"));
        };
        let directives = action.directives.iter().chain(bundle);
        let target = only(
            directives.clone().filter_map(|line| match line {
                SpecDirective::Target(target) => Some(target.as_str()),
                _ => None,
            }),
            "target",
        )?;
        let (package, logical) = qualified(target)?;
        let (source_package, source) = only(
            directives.clone().filter_map(|line| match line {
                SpecDirective::Source { package, file } => Some((package.as_str(), file)),
                _ => None,
            }),
            "source",
        )?;
        check(
            package == source_package,
            "the spec's source names another package",
        )?;
        safe_relative(&source.path)?;
        let stem = output_stem(&directives)?;
        let mut plan = Self {
            key: input_key,
            deps_key,
            target,
            package,
            logical,
            source,
            source_name: None,
            stem,
            deps: Vec::new(),
            files: Vec::new(),
            extra_outputs: Vec::new(),
            policies: Vec::new(),
        };
        for directive in directives {
            plan.include(directive)?;
        }
        plan.verify_writes()?;
        plan.verify_text(action_text_sha256, &action.key_text)?;
        let mut names = kv::values(&action.key_text, "source-name");
        plan.source_name = names.next();
        check(
            names.next().is_none(),
            "the action text has more than one source-name line",
        )?;
        Ok(plan)
    }

    fn include(&mut self, directive: &'a SpecDirective) -> Result<()> {
        match directive {
            SpecDirective::Target(_)
            | SpecDirective::Source { .. }
            | SpecDirective::DepsBundle(_) => (),
            SpecDirective::Theory(dependency) => {
                qualified(&dependency.target)?;
                object(&dependency.stem)?;
                check(
                    hex_digest(&dependency.key),
                    "a dependency's key is not a SHA-256",
                )?;
                self.deps.push(dependency);
            }
            SpecDirective::Library {
                target,
                stem,
                loads,
                ..
            } => {
                qualified(target)?;
                object(stem)?;
                for load in loads {
                    safe_relative(load)?;
                }
                self.files.push(directive);
            }
            SpecDirective::File(role, file) => {
                check(hex_digest(&file.sha256), "a file's SHA-256 is malformed")?;
                if *role == SpecFileRole::Library {
                    check(
                        safe_relative(&file.path).is_ok(),
                        "a library file is not a canonical action-src path",
                    )?;
                    check(
                        file.path.starts_with(".holbuild/action-src/"),
                        "a library file is not a canonical action-src path",
                    )?;
                }
                safe_relative(&file.path)?;
                self.files.push(directive);
            }
            SpecDirective::Order { target, .. } => {
                qualified(target)?;
                self.files.push(directive);
            }
            SpecDirective::Load(kind, name) => {
                match kind {
                    SpecLoad::Object => object(name)?,
                    _ => safe_relative(name)?,
                }
                self.files.push(directive);
            }
            SpecDirective::Option(option) => self.policies.push(option),
            SpecDirective::Output(role, path) => {
                safe_relative(path)?;
                if *role == SpecOutput::Extra {
                    self.extra_outputs.push(path);
                }
            }
            _ => return Err(reject("a theory spec contains a run directive")),
        }
        Ok(())
    }

    fn verify_writes(&self) -> Result<()> {
        let mut writes = BTreeSet::new();
        let mut write = |path: std::path::PathBuf| {
            let path = path.to_string_lossy().replace("/.hol/objs/", "/");
            check(
                writes.insert(path.clone()),
                format!("two items of the spec write {path}"),
            )
        };
        let stem = Path::new(self.stem);
        for suffix in ["sig", "sml", "dat", "ui", "uo"] {
            write(stem.with_added_extension(suffix))?;
        }
        for dependency in &self.deps {
            let stem = Path::new(&dependency.stem);
            for suffix in ["sig", "sml", "dat", "ui", "uo"] {
                write(stem.with_added_extension(suffix))?;
            }
        }
        let source_root = Path::new(".holbuild/action-src").join(self.package);
        write(source_root.join(&self.source.path))?;
        for line in &self.files {
            match line {
                SpecDirective::Library { stem, object, .. } => {
                    let suffix = match object {
                        holbuild_core::LibraryObject::Signature => "ui",
                        holbuild_core::LibraryObject::Implementation => "uo",
                    };
                    write(Path::new(stem).with_added_extension(suffix))?;
                }
                SpecDirective::File(SpecFileRole::Input, file) => {
                    write(source_root.join(&file.path))?;
                }
                SpecDirective::File(SpecFileRole::Library, file) => {
                    write(file.path.as_str().into())?;
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn verify_text(&self, declared: &str, text: &str) -> Result<()> {
        let hash = sha256_hex(text);
        check(
            hash == self.key,
            "the action text does not hash to input-key",
        )?;
        check(
            hash == declared,
            "action-text-sha256 does not match the action text",
        )?;
        for (field, expected, message) in [
            (
                "package",
                self.package,
                "the action text names another package",
            ),
            (
                "logical",
                self.logical,
                "the action text names another theory",
            ),
            (
                "source",
                self.source.path.as_str(),
                "the action text names another source",
            ),
            (
                "source-sha256",
                self.source.sha256.as_str(),
                "the source's SHA-256 does not match the action text",
            ),
            ("cache", "true", "the action sets cache = false"),
            (
                "always_reexecute",
                "false",
                "the action sets always_reexecute",
            ),
        ] {
            let actual = only(kv::values(text, field), field)?;
            check(actual == expected, message)?;
        }
        let declared: BTreeSet<_> = kv::values(text, "source_extra_output").collect();
        let actual: BTreeSet<_> = self.extra_outputs.iter().copied().collect();
        check(
            declared == actual,
            "the extra outputs do not match the action text",
        )?;
        self.verify_dependencies(text)?;
        self.verify_inputs(text)
    }

    fn verify_dependencies(&self, text: &str) -> Result<()> {
        let deps: BTreeMap<_, _> = self
            .deps
            .iter()
            .map(|dep| (dep.target.as_str(), dep.key.as_str()))
            .collect();
        let libraries: BTreeSet<_> = self
            .files
            .iter()
            .filter_map(|line| match line {
                SpecDirective::Library { target, .. } => Some(target.as_str()),
                _ => None,
            })
            .collect();
        for (target, key) in kv::values(text, "dep").filter_map(|value| value.split_once('@')) {
            let valid = deps
                .get(target)
                .map_or_else(|| libraries.contains(target), |dep| *dep == key);
            check(valid, "a dependency's key does not match the action text")?;
        }
        Ok(())
    }

    fn verify_inputs(&self, text: &str) -> Result<()> {
        let script_dir = Path::new(&self.source.path)
            .parent()
            .unwrap_or(Path::new(""));
        let mut planned = BTreeSet::new();
        for (prefix, base) in [
            ("extra_dep", Path::new("")),
            ("source_extra_dep", script_dir),
        ] {
            for value in kv::values(text, prefix) {
                let (name, hash) = value.rsplit_once('@').ok_or_else(|| {
                    reject(format!("malformed action text line {prefix}={value}"))
                })?;
                planned.insert((crate::project::under(base, name), hash));
            }
        }
        let actual: BTreeSet<_> = self
            .files
            .iter()
            .filter_map(|line| match line {
                SpecDirective::File(SpecFileRole::Input, file) => {
                    Some((file.path.as_str().into(), file.sha256.as_str()))
                }
                _ => None,
            })
            .collect();
        check(
            planned == actual,
            "the extra inputs do not match the action text",
        )
    }
}

fn output_stem<'a>(lines: &(impl Iterator<Item = &'a SpecDirective> + Clone)) -> Result<&'a str> {
    let output = |role| {
        only(
            lines.clone().filter_map(move |line| match line {
                SpecDirective::Output(kind, path) if *kind == role => Some(path.as_str()),
                _ => None,
            }),
            "theory output",
        )
    };
    let dat = output(SpecOutput::Dat)?;
    object(dat)?;
    let stem = dat
        .strip_suffix(".dat")
        .ok_or_else(|| reject("the outputs are not one theory's"))?;
    check(
        output(SpecOutput::Sig)? == format!("{stem}.sig")
            && output(SpecOutput::Sml)? == format!("{stem}.sml"),
        "the outputs are not one theory's",
    )?;
    Ok(stem)
}

fn only<T>(mut values: impl Iterator<Item = T>, name: &str) -> Result<T> {
    let first = values
        .next()
        .ok_or_else(|| reject(format!("spec has no {name}")))?;
    check(
        values.next().is_none(),
        format!("spec has more than one {name}"),
    )?;
    Ok(first)
}

fn check(ok: bool, message: impl Into<String>) -> Result<()> {
    if ok { Ok(()) } else { Err(reject(message)) }
}

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised, file_sha256, sha256_hex};
use serde::Deserialize;

use super::{package_relative, under};
use crate::cli::Invocation;
use crate::files::write_atomic;
use crate::kv;

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(crate) enum GeneratorDiagnostics {
    #[default]
    Text,
    Json,
    RetainedJson,
}

impl GeneratorDiagnostics {
    pub(crate) fn read(invocation: &Invocation) -> Self {
        match (
            invocation.flag("json"),
            invocation.flag("retain-debug-artifacts"),
        ) {
            (false, _) => Self::Text,
            (true, false) => Self::Json,
            (true, true) => Self::RetainedJson,
        }
    }

    fn failure(self, name: &str, log: &Path) -> GeneratorFailure {
        let detail = match self {
            Self::Text => format!("; log: {}", log.display()),
            Self::Json | Self::RetainedJson => {
                let text = fs::read(log).unwrap_or_default();
                if text.is_empty() {
                    String::new()
                } else {
                    format!(
                        "\n--- generator output ---\n{}--- end generator output ---\n",
                        String::from_utf8_lossy(&text)
                    )
                }
            }
        };
        GeneratorFailure {
            message: format!("generator {name} failed{detail}"),
            retained_log: (self == Self::RetainedJson).then(|| log.to_owned()),
        }
    }
}

#[derive(Debug)]
pub(crate) struct GeneratorFailure {
    message: String,
    pub(crate) retained_log: Option<PathBuf>,
}

impl std::fmt::Display for GeneratorFailure {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str(&self.message)
    }
}

impl std::error::Error for GeneratorFailure {}

#[derive(Clone, Deserialize)]
#[serde(untagged)]
enum CommandArgs {
    Strings(Vec<String>),
    WrongType(serde::de::IgnoredAny),
}

impl CommandArgs {
    fn parse(self, name: &str) -> Result<Vec<String>> {
        match self {
            Self::Strings(args) => Ok(args),
            Self::WrongType(_) => bail!("generate.{name}.command must be a string array"),
        }
    }
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Template {
    command: Option<Vec<String>>,
    inputs: Option<Vec<String>>,
    outputs: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Declaration {
    name: Option<String>,
    template: Option<String>,
    files: Option<Vec<String>>,
    command: Option<CommandArgs>,
    inputs: Option<Vec<String>>,
    outputs: Option<Vec<String>>,
    #[serde(default)]
    deps: Vec<String>,
}

pub(super) struct Generator {
    pub(super) name: String,
    pub(super) command: Vec<String>,
    pub(super) inputs: Vec<String>,
    pub(super) outputs: Vec<String>,
    pub(super) deps: Vec<String>,
}

#[derive(Default)]
pub(crate) struct Generators {
    pub(super) entries: Vec<Generator>,
    order: Vec<usize>,
    owners: BTreeMap<String, usize>,
}

impl Generators {
    pub(super) fn parse(
        declarations: Vec<Declaration>,
        templates: &BTreeMap<String, Template>,
    ) -> Result<Self> {
        let entries = declarations
            .into_iter()
            .map(|declaration| declaration.resolve(templates))
            .collect::<Result<Vec<_>>>()?;
        let mut names = BTreeMap::new();
        let mut owners = BTreeMap::new();
        for (index, generator) in entries.iter().enumerate() {
            if names.insert(generator.name.as_str(), index).is_some() {
                bail!("duplicate generator name: {}", generator.name);
            }
            for output in &generator.outputs {
                if let Some(first) = owners.insert(output.clone(), index) {
                    bail!(
                        "generator output {output} is produced by both {} and {}",
                        entries[first].name,
                        generator.name
                    );
                }
            }
        }
        let order = schedule(&entries, &names)?;
        Ok(Self {
            entries,
            order,
            owners,
        })
    }

    pub(crate) fn outputs(&self) -> impl Iterator<Item = &str> {
        self.owners.keys().map(String::as_str)
    }

    pub(crate) fn settled(
        &self,
        root: &Path,
        artifacts: &Path,
        package: &str,
    ) -> SettledGenerators {
        let mut results = BTreeMap::new();
        let mut settled = SettledGenerators::default();
        for generator in self.order.iter().map(|&index| &self.entries[index]) {
            let record = generator.receipt(artifacts, package);
            if let Some(result) = generator.settled_result(root, package, &record, &results) {
                results.insert(generator.name.as_str(), result);
                settled.files.extend(generator.files(root, record));
            } else {
                settled
                    .unsettled
                    .extend(generator.outputs.iter().map(|path| under(root, path)));
            }
        }
        settled
    }

    pub(crate) fn ensure(
        &self,
        root: &Path,
        artifacts: &Path,
        package: &str,
        diagnostics: GeneratorDiagnostics,
        wanted: impl Fn(&str) -> bool,
    ) -> Result<GeneratorUse> {
        let mut observed = GeneratorUse::default();
        if self.entries.is_empty() {
            return Ok(observed);
        }
        let mut needed = BTreeSet::new();
        let mut work: Vec<_> = self
            .owners
            .iter()
            .filter(|(path, _)| wanted(path))
            .map(|(_, &index)| self.entries[index].name.as_str())
            .collect();
        let by_name: BTreeMap<_, _> = self.entries.iter().map(|g| (g.name.as_str(), g)).collect();
        while let Some(name) = work.pop() {
            if needed.insert(name) {
                work.extend(by_name[name].deps.iter().map(String::as_str));
            }
        }
        let mut results = BTreeMap::new();
        for generator in self.order.iter().map(|&index| &self.entries[index]) {
            if needed.contains(generator.name.as_str()) {
                let key = generator.key(root, package, &results)?;
                let result = generator.materialize(
                    root,
                    artifacts,
                    package,
                    &key,
                    diagnostics,
                    &mut observed,
                )?;
                results.insert(generator.name.as_str(), result);
            }
        }
        Ok(observed)
    }
}

#[derive(Default)]
pub(crate) struct GeneratorUse {
    pub(crate) ran: bool,
    pub(crate) files: Vec<PathBuf>,
}

#[derive(Default)]
pub(crate) struct SettledGenerators {
    pub(crate) files: Vec<PathBuf>,
    pub(crate) unsettled: Vec<PathBuf>,
}

impl Declaration {
    fn resolve(self, templates: &BTreeMap<String, Template>) -> Result<Generator> {
        let name = self
            .name
            .ok_or_else(|| anyhow!("[[generate]] entry requires name"))?;
        let empty = Template::default();
        let template = match self.template.as_deref() {
            Some(key) => templates.get(key).ok_or_else(|| {
                anyhow!("generate.{name} references unknown generate template: {key}")
            })?,
            None => &empty,
        };
        let files = self.files.as_deref();
        if let Some(files) = files {
            if files.is_empty() {
                bail!("generate.{name}.files must not be empty");
            }
            if files.iter().any(String::is_empty) {
                bail!("generate.{name}.files entries must not be empty");
            }
        }
        let array = |field, declared: Option<Vec<String>>, inherited: &Option<Vec<String>>| {
            declared
                .or_else(|| inherited.clone())
                .ok_or_else(|| anyhow!("generate.{name} requires {field}"))
        };
        let args = self
            .command
            .map(|args| args.parse(&name))
            .transpose()?
            .or_else(|| template.command.clone())
            .ok_or_else(|| anyhow!("generate.{name} requires command"))?;
        let command = expand(args, files);
        let inputs = expand(
            self.inputs
                .or_else(|| template.inputs.clone())
                .unwrap_or_default(),
            files,
        );
        let outputs = expand(array("outputs", self.outputs, &template.outputs)?, files);
        if name.is_empty() {
            bail!("generate.name must not be empty");
        }
        if command.is_empty() {
            bail!("generate.{name}.command must not be empty");
        }
        if outputs.is_empty() {
            bail!("generate.{name}.outputs must not be empty");
        }
        for input in &inputs {
            package_relative(&format!("generate.{name}.inputs"), input)?;
        }
        let outputs = outputs
            .into_iter()
            .map(|path| {
                let field = format!("generate.{name}.outputs");
                package_relative(&field, &path)?;
                let original = path;
                let path = under(Path::new(""), &original);
                if path.as_os_str().is_empty() {
                    bail!("{field} must name a file: {original}");
                }
                Ok(path.to_string_lossy().into_owned())
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(Generator {
            name,
            command,
            inputs,
            outputs,
            deps: self.deps,
        })
    }
}

fn expand(values: Vec<String>, files: Option<&[String]>) -> Vec<String> {
    let Some(files) = files else {
        return values;
    };
    let mut expanded = Vec::new();
    for value in values {
        if value.contains("{file}") {
            expanded.extend(files.iter().map(|file| value.replace("{file}", file)));
        } else {
            expanded.push(value);
        }
    }
    expanded
}

fn schedule(entries: &[Generator], names: &BTreeMap<&str, usize>) -> Result<Vec<usize>> {
    let mut dependents = vec![Vec::new(); entries.len()];
    let mut indegrees = Vec::with_capacity(entries.len());
    for (index, generator) in entries.iter().enumerate() {
        let prereqs = generator
            .deps
            .iter()
            .map(|name| {
                names.get(name.as_str()).copied().ok_or_else(|| {
                    anyhow!(
                        "generator {} depends on unknown generator {name}",
                        generator.name
                    )
                })
            })
            .collect::<Result<BTreeSet<_>>>()?;
        for &prereq in &prereqs {
            dependents[prereq].push(index);
        }
        indegrees.push(prereqs.len());
    }
    let mut ready: VecDeque<_> = (0..entries.len()).filter(|&i| indegrees[i] == 0).collect();
    let mut result = Vec::with_capacity(entries.len());
    while let Some(index) = ready.pop_front() {
        result.push(index);
        for &dependent in &dependents[index] {
            indegrees[dependent] -= 1;
            if indegrees[dependent] == 0 {
                ready.push_back(dependent);
            }
        }
    }
    if result.len() != entries.len() {
        bail!("generator dependency cycle");
    }
    Ok(result)
}

impl Generator {
    fn key(&self, root: &Path, package: &str, results: &BTreeMap<&str, String>) -> Result<String> {
        let mut lines = vec![
            "holbuild-generate-v1".to_owned(),
            format!("package={package}"),
            format!("name={}", self.name),
        ];
        lines.extend(
            self.command
                .iter()
                .map(|arg| format!("command_arg_sha256={}", sha256_hex(arg))),
        );
        for relative in &self.inputs {
            let path = under(root, relative);
            if !path.is_file() {
                bail!(
                    "generator {} input not found: {}",
                    self.name,
                    path.display()
                );
            }
            lines.push(format!("input={relative}@{}", file_sha256(&path)?));
        }
        lines.extend(
            self.deps
                .iter()
                .map(|dep| format!("dep={dep}@{}", results[dep.as_str()])),
        );
        Ok(sha256_hex(kv::render(&lines)))
    }

    fn result_text(&self, root: &Path, key: &str) -> Result<String> {
        let mut lines = vec![
            "holbuild-generate-result-v1".to_owned(),
            format!("input_key={key}"),
        ];
        for relative in &self.outputs {
            let path = under(root, relative);
            if !path.is_file() {
                bail!(
                    "generator {} did not produce declared output: {relative}",
                    self.name
                );
            }
            lines.push(format!("output={relative}@{}", file_sha256(&path)?));
        }
        Ok(kv::render(&lines))
    }

    fn materialize(
        &self,
        root: &Path,
        artifacts: &Path,
        package: &str,
        key: &str,
        diagnostics: GeneratorDiagnostics,
        observed: &mut GeneratorUse,
    ) -> Result<String> {
        let record = self.receipt(artifacts, package);
        observed.files.extend(self.files(root, record.clone()));
        if let Some(result) = self.current_result(root, &record, key) {
            return Ok(result);
        }
        let log = record.with_extension("log");
        self.run(root, &log, diagnostics)?;
        observed.ran = true;
        let text = self.result_text(root, key)?;
        write_atomic(&record, &text)?;
        Ok(sha256_hex(text))
    }

    fn receipt(&self, artifacts: &Path, package: &str) -> PathBuf {
        artifacts.join("generate").join(format!(
            "{}.key",
            sha256_hex(format!("{package}:{}", self.name))
        ))
    }

    fn files<'a>(&'a self, root: &'a Path, record: PathBuf) -> impl Iterator<Item = PathBuf> + 'a {
        self.inputs
            .iter()
            .chain(&self.outputs)
            .map(|path| under(root, path))
            .chain([record])
    }

    fn settled_result(
        &self,
        root: &Path,
        package: &str,
        record: &Path,
        results: &BTreeMap<&str, String>,
    ) -> Option<String> {
        if self
            .deps
            .iter()
            .any(|dep| !results.contains_key(dep.as_str()))
        {
            return None;
        }
        self.key(root, package, results)
            .ok()
            .and_then(|key| self.current_result(root, record, &key))
    }

    fn current_result(&self, root: &Path, record: &Path, key: &str) -> Option<String> {
        let text = fs::read_to_string(record).ok()?;
        let current = self.result_text(root, key).ok()?;
        current
            .lines()
            .all(|line| text.lines().any(|entry| entry == line))
            .then(|| sha256_hex(text))
    }

    fn run(&self, root: &Path, log: &Path, diagnostics: GeneratorDiagnostics) -> Result<()> {
        let temporary = (diagnostics == GeneratorDiagnostics::Json)
            .then(tempfile::NamedTempFile::new)
            .transpose()?;
        let log = temporary
            .as_ref()
            .map_or(log, tempfile::NamedTempFile::path);
        for relative in &self.outputs {
            if let Some(parent) = under(root, relative).parent() {
                fs::create_dir_all(parent)?;
            }
        }
        if let Some(parent) = log.parent() {
            fs::create_dir_all(parent)?;
        }
        let (program, args) = self.command.split_first().unwrap_or_else(|| unreachable!());
        let status = Supervised::spawn(&ChildSpec {
            program: program.into(),
            args: args.iter().map(OsString::from).collect(),
            env: Vec::new(),
            dir: root.to_owned(),
            output: ChildOutput::File(log.to_owned()),
            oom_score: None,
            mutation_lease: None,
        })?
        .wait()?;
        if status.code != 0 {
            return Err(diagnostics.failure(&self.name, log).into());
        }
        Ok(())
    }
}

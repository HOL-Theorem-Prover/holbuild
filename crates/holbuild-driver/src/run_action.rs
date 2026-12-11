mod cache;
mod options;
mod selection;
mod specs;

pub(crate) use cache::cached_run;
pub(crate) use options::{Options, output_name};

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::{ActionState, BatchState, BatchSubmission};

use crate::analysis::Analysis;
use crate::command_summary::FleetSummary;
use crate::files::write_atomic;
use crate::lock::ProjectLock;
use crate::plan::{Plan, Sigobj};
use crate::project::{Graph, Project};
use crate::remote::{BatchOutcome, CacheClient, Coordinator, SubmitKind, SubmitOptions};
use crate::theory_specs::SpecDependencies;
use crate::toolchain::{Kernel, Toolchain};
use options::Mode;
use selection::Selection;
use specs::{RunInputs, RunSpec};

#[derive(Debug)]
pub(crate) struct NeedsRemote(pub(crate) String);

impl fmt::Display for NeedsRemote {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(&self.0)
    }
}

impl std::error::Error for NeedsRemote {}

pub(crate) fn run(mut options: Options, summary: &mut FleetSummary) -> Result<()> {
    if crate::project::offline() {
        bail!(
            "offline: cannot run a remote action; run once without --offline (and unset HOLBUILD_OFFLINE) to prepare it"
        );
    }
    let project = Project::discover(options.source_dir.take())?;
    let cache_root = &options.cache_root;
    let graph = Graph::resolve(&project, cache_root, Kernel::Standard)?;
    let hol = graph.hol()?;
    let tc = Toolchain::cached_for_run(hol, cache_root)?;
    let cache = project
        .remote_cache
        .client(options.cache_url.as_deref(), crate::project::offline())?
        .context("run-action needs a remote cache: pass --remote-cache URL")?;
    let lock = ProjectLock::acquire(&project.holbuild_dir(), "run-action")?;
    let sigobj = tc.holdir.join("sigobj");
    let sources = graph.sources(&tc)?;
    let selection = Selection::read(&options.targets, &options.loads, &sigobj, &sources)?;
    let jobs = project.jobs.map_or(1, std::num::NonZeroUsize::get);
    let analysis = Analysis::new(&tc, cache_root, jobs);
    let plan = Plan::new(&sources, &selection.indices(), &analysis, &Sigobj(&sigobj))?;
    let selection = selection.into_plan(&sources, &plan, options.closure);
    let keys = plan.input_keys(&tc.action_key);
    let dependencies = SpecDependencies {
        project: &project,
        plan: &plan,
        keys: &keys,
    };
    let inputs = RunInputs::read(&options)?;
    let specs = inputs.specs(&tc, hol, &options, &selection, &dependencies)?;
    drop(lock);
    let remote = &cache;
    let cache = crate::theory_cache::TheoryCache::new(cache_root, Some(remote));
    let held = options.held.as_ref().map(fs::read_to_string).transpose()?;
    let held = held
        .as_deref()
        .into_iter()
        .flat_map(str::split_ascii_whitespace)
        .collect();
    match &options.mode {
        Mode::Export => export(&project, remote, &cache, &inputs, &specs),
        Mode::Fetch => fetch(&options, remote, &specs, &held, &BTreeSet::new(), None),
        Mode::Run {
            coordinator,
            profile,
        } => run_remote(
            &options,
            remote,
            &inputs,
            &specs,
            (coordinator, profile.as_deref()),
            &held,
            summary,
        ),
    }
}

fn upload(cache: &CacheClient, digest: &str, path: &Path) -> Result<()> {
    if !cache.put_blob(digest, path)? {
        bail!("could not upload remote blob {digest}");
    }
    Ok(())
}

fn upload_inputs<'a>(
    cache: &CacheClient,
    inputs: &'a RunInputs,
    specs: impl IntoIterator<Item = &'a RunSpec>,
) -> Result<()> {
    let files: BTreeMap<&str, &PathBuf> = inputs
        .files()
        .map(|input| (input.file.sha256.as_str(), &input.path))
        .chain(
            specs
                .into_iter()
                .flat_map(|spec| spec.files.iter().map(|(sha, path)| (sha.as_str(), path))),
        )
        .collect();
    for (digest, path) in files {
        upload(cache, digest, path)?;
    }
    Ok(())
}

fn ready(cache: &crate::theory_cache::TheoryCache<'_>, spec: &RunSpec) -> Result<bool> {
    for dependency in &spec.theories {
        if !cache.require_remote(&dependency.key)? {
            let context = &spec.action.theory;
            let name = &dependency.target;
            let detail = if context == name {
                context.clone()
            } else {
                format!("{context} needs {name}, which")
            };
            eprintln!(
                "holbuild: run-action: {detail} is not in the local or remote cache for its current inputs; build it first"
            );
            return Ok(false);
        }
    }
    Ok(true)
}

fn export(
    project: &Project,
    remote: &CacheClient,
    cache: &crate::theory_cache::TheoryCache<'_>,
    inputs: &RunInputs,
    specs: &[RunSpec],
) -> Result<()> {
    let mut exported = Vec::new();
    for spec in specs {
        if ready(cache, spec)? {
            exported.push(spec);
        }
    }
    upload_inputs(remote, inputs, exported.iter().copied())?;
    for spec in &exported {
        let path = project
            .holbuild_dir()
            .join("run-specs")
            .join(&spec.action.spec_sha256);
        write_atomic(&path, &spec.text)?;
        upload(remote, &spec.action.spec_sha256, &path)?;
        println!(
            "{} {} {}",
            spec.action.theory, spec.action.input_key, spec.action.spec_sha256
        );
    }
    if exported.len() != specs.len() {
        bail!("run-action: some targets aren't built; see above");
    }
    Ok(())
}

fn run_remote(
    options: &Options,
    cache: &CacheClient,
    inputs: &RunInputs,
    specs: &[RunSpec],
    service: (&str, Option<&str>),
    held: &BTreeSet<&str>,
    summary: &mut FleetSummary,
) -> Result<()> {
    let (endpoint, profile) = service;
    let theory_cache = crate::theory_cache::TheoryCache::new(&options.cache_root, Some(cache));
    let mut uncached = Vec::new();
    for spec in specs {
        if !held.contains(spec.action.input_key.as_str())
            && !cached_run(cache, &spec.action.input_key, &options.outputs)?
        {
            uncached.push(spec);
        }
    }
    if uncached.is_empty() {
        return fetch(options, cache, specs, held, &BTreeSet::new(), None);
    }
    let mut exported = Vec::new();
    for spec in &uncached {
        if ready(&theory_cache, spec)? {
            exported.push(*spec);
        }
    }
    let refused = exported.len() != uncached.len();
    let pending = uncached
        .iter()
        .map(|spec| spec.action.input_key.as_str())
        .collect();
    if exported.is_empty() {
        fetch(options, cache, specs, held, &pending, None)?;
        bail!("run-action: some targets aren't built; see above");
    }
    let batch = export_batch(cache, inputs, &exported)?;
    let coordinator = Coordinator::new(endpoint)?;
    let submit = SubmitOptions {
        kind: SubmitKind::Run { profile },
        max_heap: options.max_heap,
        wait_unreachable: true,
        reattach: Some(String::new()),
        detach: false,
    };
    match coordinator.run_batch(&batch, &submit, summary) {
        Ok(outcome) => fetch(options, cache, specs, held, &pending, Some(&outcome))?,
        Err(error) if error.to_string() == "interrupted" => return Err(error),
        Err(error) => {
            fetch(options, cache, specs, held, &pending, None).ok();
            return Err(NeedsRemote(format!("remote execution: {error:#}")).into());
        }
    }
    if refused {
        bail!("run-action: some targets aren't built; see above");
    }
    Ok(())
}

fn export_batch(
    cache: &CacheClient,
    inputs: &RunInputs,
    exported: &[&RunSpec],
) -> Result<BatchSubmission> {
    upload_inputs(cache, inputs, exported.iter().copied())?;
    let mut batch = BatchSubmission::default();
    for spec in exported {
        let mut file = tempfile::NamedTempFile::new()?;
        file.write_all(spec.text.as_bytes())?;
        upload(cache, &spec.action.spec_sha256, file.path())?;
        batch.actions.push(spec.action.clone());
    }
    Ok(batch)
}

fn fetch(
    options: &Options,
    cache: &CacheClient,
    specs: &[RunSpec],
    held: &BTreeSet<&str>,
    uncached: &BTreeSet<&str>,
    outcome: Option<&BatchOutcome>,
) -> Result<()> {
    let dir = options.output_dir.as_ref().expect("checked outputs-dir");
    let mut lost = 0;
    let mut fetch_error = None;
    for spec in specs {
        let key = spec.action.input_key.as_str();
        let status = if held.contains(key) {
            "held".to_owned()
        } else {
            match restore(
                cache,
                dir,
                spec,
                &options.outputs,
                uncached.contains(key),
                outcome,
            ) {
                Ok(status) => {
                    if status == "missing"
                        && (!uncached.contains(key)
                            || outcome.is_some_and(|view| {
                                view.action(key)
                                    .is_some_and(|action| action.state == ActionState::Done)
                            }))
                    {
                        lost += 1;
                    }
                    status
                }
                Err(error) => {
                    fetch_error.get_or_insert(error);
                    "missing".to_owned()
                }
            }
        };
        println!("{} {key} {status}", spec.action.theory);
    }
    if let Some(error) = fetch_error {
        return Err(error);
    }
    if let Some(verdict) = outcome.and_then(|outcome| outcome.verdict.as_ref()) {
        match verdict.state {
            BatchState::Done => {}
            BatchState::Cancelled => bail!("remote execution: batch cancelled"),
            BatchState::Failed | BatchState::Running => {
                let reason = verdict.failure.as_deref().unwrap_or("batch failed");
                return Err(NeedsRemote(format!("remote execution: {reason}")).into());
            }
        }
    }
    if lost > 0 && !matches!(options.mode, Mode::Fetch) {
        return Err(NeedsRemote(format!(
            "remote execution: could not fetch the outputs of {lost} runs from the remote cache"
        ))
        .into());
    }
    Ok(())
}

fn restore(
    cache: &CacheClient,
    dir: &Path,
    spec: &RunSpec,
    outputs: &[String],
    submitted: bool,
    outcome: Option<&BatchOutcome>,
) -> Result<String> {
    let event = outcome.and_then(|outcome| outcome.action(&spec.action.input_key));
    if let Some(event) = event
        && event.state == ActionState::Failed
    {
        cache::fetch_failed(cache, dir, spec, event)?;
        return Ok(format!(
            "failed {}",
            event.last_failure.as_deref().unwrap_or("unknown")
        ));
    }
    let done = event.is_some_and(|event| event.state == ActionState::Done);
    if (!submitted || done) && cache::fetch(cache, dir, spec, outputs, done)? {
        Ok(if done { "done" } else { "cached" }.to_owned())
    } else {
        Ok("missing".to_owned())
    }
}

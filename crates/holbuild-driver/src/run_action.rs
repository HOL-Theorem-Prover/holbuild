mod cache;
mod options;
mod specs;

pub(crate) use cache::cached_run;
pub(crate) use options::{Options, command, output_name};

use std::collections::BTreeSet;
use std::env;
use std::fmt;
use std::fs;
use std::io::Write as _;
use std::path::Path;

use anyhow::{Result, bail};
use holbuild_core::{ActionState, BatchState, BatchSubmission};

use crate::files::write_atomic;
use crate::project::{Graph, Project};
use crate::remote::{BatchOutcome, CacheClient, Coordinator, SubmitOptions, open_cache};
use crate::toolchain::{self, Kernel, Toolchain};
use options::Mode;
use specs::{RunInputs, RunSpec};

#[derive(Debug)]
pub(crate) struct NeedsRemote(String);

impl fmt::Display for NeedsRemote {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(&self.0)
    }
}

impl std::error::Error for NeedsRemote {}

pub(crate) fn run(mut options: Options) -> Result<()> {
    if env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
        bail!(
            "offline: cannot run a remote action; run once without --offline (and unset HOLBUILD_OFFLINE) to prepare it"
        );
    }
    let project = Project::discover(options.source_dir.take())?;
    let cache_root = toolchain::cache_root()?;
    let graph = Graph::resolve(&project, &cache_root, Kernel::Standard)?;
    let hol = graph.hol()?;
    let tc = Toolchain::cached_for_run(hol, &cache_root)?;
    let cache = open_cache("run-action", options.cache_url.as_deref())?;
    let inputs = RunInputs::read(&options, &tc.holdir.join("sigobj"))?;
    let specs = inputs.specs(&tc, hol, &options)?;
    match &options.mode {
        Mode::Export => export(&project, &cache, &inputs, &specs),
        Mode::Fetch => fetch(
            &options,
            &cache,
            &specs,
            &BTreeSet::new(),
            &BTreeSet::new(),
            None,
        ),
        Mode::Run {
            coordinator,
            profile,
        } => run_remote(
            &options,
            &cache,
            &inputs,
            &specs,
            coordinator,
            profile.as_deref(),
        ),
    }
}

fn upload(cache: &CacheClient, digest: &str, path: &Path) -> Result<()> {
    if !cache.put_blob(digest, path)? {
        bail!("could not upload remote blob {digest}");
    }
    Ok(())
}

fn upload_inputs(cache: &CacheClient, inputs: &RunInputs) -> Result<()> {
    let mut seen = BTreeSet::new();
    for input in inputs.files() {
        if seen.insert(&input.file.sha256) {
            upload(cache, &input.file.sha256, &input.path)?;
        }
    }
    Ok(())
}

fn export(
    project: &Project,
    cache: &CacheClient,
    inputs: &RunInputs,
    specs: &[RunSpec],
) -> Result<()> {
    upload_inputs(cache, inputs)?;
    for spec in specs {
        let path = project
            .holbuild_dir()
            .join("run-specs")
            .join(&spec.action.spec_sha256);
        write_atomic(&path, &spec.text)?;
        upload(cache, &spec.action.spec_sha256, &path)?;
        println!(
            "{} {} {}",
            spec.action.theory, spec.action.input_key, spec.action.spec_sha256
        );
    }
    Ok(())
}

fn run_remote(
    options: &Options,
    cache: &CacheClient,
    inputs: &RunInputs,
    specs: &[RunSpec],
    endpoint: &str,
    profile: Option<&str>,
) -> Result<()> {
    let held = options.held.as_ref().map(fs::read_to_string).transpose()?;
    let held: BTreeSet<_> = held
        .as_deref()
        .into_iter()
        .flat_map(str::split_ascii_whitespace)
        .collect();
    let mut uncached = Vec::new();
    for spec in specs {
        if !held.contains(spec.action.input_key.as_str())
            && !cached_run(cache, &spec.action.input_key, &options.outputs)?
        {
            uncached.push(spec);
        }
    }
    if uncached.is_empty() {
        return fetch(options, cache, specs, &held, &BTreeSet::new(), None);
    }
    upload_inputs(cache, inputs)?;
    let mut batch = BatchSubmission::default();
    for spec in &uncached {
        let mut file = tempfile::NamedTempFile::new()?;
        file.write_all(spec.text.as_bytes())?;
        upload(cache, &spec.action.spec_sha256, file.path())?;
        batch.actions.push(spec.action.clone());
    }
    let coordinator = Coordinator::new(endpoint)?;
    let submit = SubmitOptions {
        run: true,
        profile,
        max_heap: options.max_heap,
        wait_unreachable: true,
        detach: false,
    };
    let outcome = coordinator.run_batch(&batch, &submit).map_err(|error| {
        if error.to_string() == "interrupted" {
            error
        } else {
            NeedsRemote(format!("remote execution: {error:#}")).into()
        }
    })?;
    let uncached = uncached
        .iter()
        .map(|spec| spec.action.input_key.as_str())
        .collect();
    fetch(options, cache, specs, &held, &uncached, Some(&outcome))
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
    for spec in specs {
        let key = spec.action.input_key.as_str();
        let status = if held.contains(key) {
            "held".to_owned()
        } else {
            restore(
                cache,
                dir,
                spec,
                &options.outputs,
                uncached.contains(key),
                outcome,
            )?
        };
        if status == "missing" {
            lost += 1;
        }
        println!("{} {key} {status}", spec.action.theory);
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

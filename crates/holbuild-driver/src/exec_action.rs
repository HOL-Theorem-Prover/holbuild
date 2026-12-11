mod child;
mod diagnostics;
mod run;
mod spec;
mod trust;

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::fmt;
use std::fs;
use std::io;
use std::num::NonZeroU32;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Instant;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, ArgMatches, Command, value_parser};
use holbuild_core::{
    ActionFailure, ActionResult, ActionSpec, InlineBlob, MissingInput, MissingKind, RecordLock,
    ResultLog, ResultStatus, file_sha256, sha256_hex,
};

use crate::files::write_atomic;
use crate::machine_memory::Cooperation;
use crate::project::GitDependency;
use crate::remote::{CacheClient, open_cache};
use crate::run_action::cached_run;
use crate::toolchain::{self, Toolchain};
use child::now_ms;
use run::RunStage;
use spec::RunPlan;

const MAX_INLINE_LOG: u64 = 64 * 1024;
const RUN_LOG: &str = ".holbuild/run.log";

pub(crate) use trust::check_config as sandbox_check;

pub(crate) struct Options {
    spec: String,
    result: Option<PathBuf>,
    cached_spec: Option<PathBuf>,
    blobs: Vec<PathBuf>,
    inline_log: bool,
    cache_url: Option<String>,
    max_heap: Option<NonZeroU32>,
    cooperation: Option<Cooperation>,
}

pub(crate) fn command() -> Command {
    Command::new("exec-action")
        .about("Execute one remote action spec")
        .arg(Arg::new("spec").value_name("SPEC-SHA256"))
        .args(["result", "spec-file"].into_iter().map(|name| {
            Arg::new(name)
                .long(name)
                .value_parser(value_parser!(PathBuf))
        }))
        .args(
            ["cache-limit-gb", "cache-reserve-gb", "cache-min-free-gb"]
                .into_iter()
                .map(|name| Arg::new(name).long(name).value_parser(value_parser!(u64))),
        )
        .arg(
            Arg::new("blob-file")
                .long("blob-file")
                .value_parser(value_parser!(PathBuf))
                .action(ArgAction::Append),
        )
        .args(
            [
                "inline-log",
                "sweep-only",
                "share-heaps",
                "share-deps-heap",
                "answer-before-upload",
                "pipeline",
                "last-host",
                "cone-records",
            ]
            .into_iter()
            .map(|name| Arg::new(name).long(name).action(ArgAction::SetTrue)),
        )
        .args(
            ["ahead-parent", "ahead-wait-seconds", "checkout"]
                .into_iter()
                .map(|name| Arg::new(name).long(name).action(ArgAction::Append)),
        )
}

impl Options {
    pub(crate) fn parse(matches: &ArgMatches) -> Result<Self> {
        if matches.get_flag("share-heaps") && matches.get_flag("share-deps-heap") {
            bail!("exec-action takes --share-heaps or --share-deps-heap, not both");
        }
        if matches.get_one::<u64>("cache-limit-gb").is_none() {
            bail!("exec-action requires --cache-limit-gb N");
        }
        let spec = matches.get_one::<String>("spec").cloned();
        if matches.get_flag("sweep-only") {
            if spec.is_some() {
                bail!("exec-action --sweep-only takes no SPEC-SHA256");
            }
            bail!("exec-action --sweep-only: not supported by this build yet");
        }
        let max_heap = matches.get_one::<NonZeroU32>("max-heap").copied();
        let cooperation = Cooperation::configure(
            matches
                .get_one::<OsString>("cooperate-dir")
                .map(PathBuf::from),
            None,
            None,
            max_heap,
        )?;
        Ok(Self {
            spec: spec.ok_or_else(|| anyhow::anyhow!("exec-action requires SPEC-SHA256"))?,
            result: matches.get_one::<PathBuf>("result").cloned(),
            cached_spec: matches.get_one::<PathBuf>("spec-file").cloned(),
            blobs: matches
                .get_many::<PathBuf>("blob-file")
                .into_iter()
                .flatten()
                .cloned()
                .collect(),
            inline_log: matches.get_flag("inline-log"),
            cache_url: matches.get_one::<String>("remote-cache").cloned(),
            max_heap,
            cooperation,
        })
    }
}

pub(crate) fn run(options: Options) -> Result<ExitCode> {
    let started = Instant::now();
    let started_ms = now_ms();
    let cache_dir = toolchain::cache_root()?;
    let root = ActionRoot::new(&cache_dir)?;
    let log_path = root.path.join(RUN_LOG);
    let mut result = ActionResult::new(options.spec.clone(), None, ResultStatus::Built);
    result.phases_ms.insert("started".to_owned(), started_ms);
    let outcome = open_cache("exec-action", options.cache_url.as_deref()).and_then(|cache| {
        let outcome = execute(&options, &cache, &cache_dir, &root.path, &mut result);
        if log_path.is_file() {
            result.phases_ms.insert("logstart".to_owned(), now_ms());
            let inline = options.inline_log
                && outcome
                    .as_ref()
                    .err()
                    .and_then(|error| error.downcast_ref::<Failure>())
                    .is_some_and(|failure| failure.kind.is_final());
            match publish_log(&cache, &log_path, inline) {
                Ok(log) => result.log = log,
                Err(error) => {
                    eprintln!("holbuild: warning: could not publish the action log: {error:#}");
                }
            }
            result.phases_ms.insert("logend".to_owned(), now_ms());
        }
        outcome
    });
    result.status = match outcome {
        Ok(status) => status,
        Err(error) => {
            let known = error.downcast_ref::<Failure>();
            let kind = known.map_or(ActionFailure::Internal, |failure| failure.kind);
            result.memory_cause = known
                .and_then(|failure| failure.memory_cause)
                .map(str::to_owned);
            if let Some(key) = known.and_then(|failure| failure.missing.as_ref()) {
                result.missing.push(MissingInput {
                    kind: MissingKind::Blob,
                    key: key.clone(),
                });
            }
            eprintln!("holbuild: exec-action failed: {error:#}");
            result.detail = Some(format!("{error:#}"));
            ResultStatus::Failed(kind)
        }
    };
    result.max_heap_mb = options.max_heap.map(|heap| u64::from(heap.get()));
    result.wall_ms = u64::try_from(started.elapsed().as_millis()).ok();
    result.phases_ms.insert("finished".to_owned(), now_ms());
    if let Some(path) = options.result {
        write_atomic(&path, &result.to_string())?;
    }
    Ok(exit_status(result.status))
}

struct ActionRoot {
    path: PathBuf,
    _lock: RecordLock,
}

impl ActionRoot {
    fn new(cache: &Path) -> Result<Self> {
        fs::create_dir_all(cache)?;
        let lock = RecordLock::exclusive(&cache.join("action.lock"))?;
        let path = cache.join("action");
        match fs::remove_dir_all(&path) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        fs::create_dir(&path)?;
        Ok(Self { path, _lock: lock })
    }
}

impl Drop for ActionRoot {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.path).ok();
    }
}

fn execute(
    options: &Options,
    cache: &CacheClient,
    cache_dir: &Path,
    root: &Path,
    result: &mut ActionResult,
) -> Result<ResultStatus> {
    if env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
        bail!("offline: cannot execute a remote action");
    }
    let spec = read_spec(options, cache, root)?;
    result.input_key = Some(spec::key(&spec).to_owned());
    spec::validate(&spec)?;
    let holbuild_core::SpecIdentity::Run { run_key } = &spec.identity else {
        return Err(reject(
            "exec-action: theory specs are not supported by this build yet",
        ));
    };
    let plan = RunPlan::read(&spec, run_key)?;
    if cached_run(cache, run_key, &plan.outputs)? {
        return Ok(ResultStatus::Cached);
    }
    trust::require(&spec.toolchain, cache_dir)?;
    let dependency = GitDependency {
        git: spec.toolchain.git.clone(),
        rev: spec.toolchain.rev.clone(),
    };
    let toolchain = Toolchain::cached_for_run(&dependency, cache_dir)
        .map_err(|error| fail(ActionFailure::Toolchain, error.to_string()))?;
    if plan.context_key != toolchain.action_key {
        return Err(fail(
            ActionFailure::Toolchain,
            "the toolchain's identity does not match the run text",
        ));
    }
    let inline = options
        .blobs
        .iter()
        .map(|path| Ok((file_sha256(path)?, path.as_path())))
        .collect::<Result<BTreeMap<_, _>>>()?;
    let stage = RunStage::create(root)?;
    stage.execute(&plan, &toolchain.holdir, options, cache, &inline, result)?;
    result.phases_ms.insert("publishstart".to_owned(), now_ms());
    let publication = stage.publish(&plan, run_key, cache);
    result.phases_ms.insert("publishend".to_owned(), now_ms());
    publication
}

fn read_spec(options: &Options, cache: &CacheClient, root: &Path) -> Result<ActionSpec> {
    let hash = &options.spec;
    let text = if let Some(path) = &options.cached_spec {
        let text = fs::read_to_string(path)?;
        if sha256_hex(&text) != *hash {
            return Err(reject(format!(
                "the spec file {} does not have digest {hash}",
                path.display()
            )));
        }
        text
    } else {
        let path = root.join("spec");
        if !cache.fetch_blob(hash, None, &path)? {
            return Err(reject(format!("the cache has no spec {hash}")));
        }
        fs::read_to_string(path)?
    };
    text.parse().map_err(reject)
}

fn publish_log(cache: &CacheClient, path: &Path, inline: bool) -> Result<Option<ResultLog>> {
    let sha256 = file_sha256(path)?;
    if !cache.put_blob(&sha256, path)? {
        return Ok(None);
    }
    let size = fs::metadata(path)?.len();
    let inline = if inline && size <= MAX_INLINE_LOG {
        InlineBlob::new(fs::read(path)?)
            .ok()
            .filter(|blob| blob.sha256() == sha256)
    } else {
        None
    };
    Ok(Some(ResultLog {
        sha256,
        size: Some(size),
        inline,
    }))
}

fn exit_status(status: ResultStatus) -> ExitCode {
    let status = match status {
        ResultStatus::Built | ResultStatus::Cached => 0,
        ResultStatus::Failed(failure) if failure.is_final() => 1,
        ResultStatus::Failed(ActionFailure::Memory) => 2,
        ResultStatus::Failed(ActionFailure::SpecRejected) => 4,
        ResultStatus::Failed(_) => 3,
    };
    ExitCode::from(status)
}

#[derive(Debug)]
struct Failure {
    kind: ActionFailure,
    message: String,
    missing: Option<String>,
    memory_cause: Option<&'static str>,
}

impl fmt::Display for Failure {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(&self.message)
    }
}

impl std::error::Error for Failure {}

fn fail(kind: ActionFailure, message: impl Into<String>) -> anyhow::Error {
    Failure {
        kind,
        message: message.into(),
        missing: None,
        memory_cause: None,
    }
    .into()
}

fn reject(message: impl Into<String>) -> anyhow::Error {
    fail(ActionFailure::SpecRejected, message)
}

fn missing(key: String) -> anyhow::Error {
    Failure {
        kind: ActionFailure::InputMissing,
        message: format!("missing blob {key}"),
        missing: Some(key),
        memory_cause: None,
    }
    .into()
}

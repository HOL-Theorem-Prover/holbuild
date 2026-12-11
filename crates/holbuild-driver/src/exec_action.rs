mod child;
mod diagnostics;
mod inputs;
mod path;
mod resident;
mod run;
mod spec;
mod theory;
mod trust;

use std::ffi::OsString;
use std::fmt;
use std::fs;
use std::io::{self, Write as _};
use std::num::NonZeroU32;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use holbuild_core::{
    ActionFailure, ActionResult, ActionSpec, InlineBlob, MissingInput, MissingKind, RecordLock,
    ResultLog, ResultStatus, SpecToolchain, file_sha256, sha256_hex,
};

use crate::cache_gc::WorkerCap;
use crate::cancellation::{Cancellation, Interrupt};
use crate::cli::Invocation;
use crate::execution_options::ExecutionOptions;
use crate::files::write_atomic;
use crate::machine_memory::Cooperation;
use crate::project::GitDependency;
use crate::remote::{CacheClient, open_cache};
use crate::run_action::cached_run;
use crate::shared_heap::HeapPublication;
use crate::shared_prefix::PrefixUpload;
use crate::toolchain::Toolchain;
use child::now_ms;
use inputs::WorkerFiles;
use resident::Resident;
use run::RunStage;
use spec::RunPlan;

const MAX_INLINE_LOG: u64 = 64 * 1024;
const RUN_LOG: &str = ".holbuild/run.log";
const POST_RESULT_BUDGET: Duration = Duration::from_secs(100);

pub(crate) use trust::check_config as sandbox_check;

struct Options {
    cap: WorkerCap,
    spec: String,
    result: Option<PathBuf>,
    cached_spec: Option<PathBuf>,
    blobs: Vec<PathBuf>,
    inline_log: bool,
    heaps: HeapSharing,
    cache_root: PathBuf,
    cache_url: Option<String>,
    max_heap: Option<NonZeroU32>,
    cooperation: Option<Cooperation>,
}

#[derive(Default)]
struct WorkerPublications {
    heap: Option<HeapPublication>,
    prefix: Option<PrefixUpload>,
}

impl WorkerPublications {
    fn publish(&mut self, cache: &CacheClient, reads: &mut u64) -> Option<u64> {
        let prefix = self.prefix.take();
        if let Some(heap) = self.heap.take() {
            return Some(heap.publish(cache, prefix, reads));
        }
        prefix.map(|prefix| {
            prefix.publish(cache, reads).unwrap_or_else(|error| {
                eprintln!(
                    "holbuild: warning: could not publish the shared failed prefix: {error:#}"
                );
                0
            })
        })
    }

    fn publish_before_result(&mut self, cache: &CacheClient, result: &mut ActionResult) {
        let sharing = Instant::now();
        let mut reads = 0;
        if let Some(published) = self.publish(cache, &mut reads) {
            result.phases_ms.insert("pubckptn".to_owned(), published);
            if reads != 0 {
                result.phases_ms.insert("pubgetn".to_owned(), reads);
            }
            let elapsed = u64::try_from(sharing.elapsed().as_millis()).unwrap_or(u64::MAX);
            result.phases_ms.insert("share".to_owned(), elapsed);
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HeapSharing {
    Off,
    Deps,
    All,
}

pub(crate) fn invoke(invocation: &Invocation) -> Result<()> {
    let cap = WorkerCap::read(invocation)?;
    let cache_root = invocation.cache_root()?;
    if invocation.flag("sweep-only") {
        if !invocation.targets.is_empty() {
            bail!("exec-action --sweep-only takes no SPEC-SHA256");
        }
        let _lock = action_lock(&cache_root)?;
        cap.sweep(&cache_root, false);
        return Ok(());
    }
    run(Options::parse(invocation, cap, cache_root)?)
}

impl Options {
    fn parse(invocation: &Invocation, cap: WorkerCap, cache_root: PathBuf) -> Result<Self> {
        if invocation.flag("share-heaps") && invocation.flag("share-deps-heap") {
            bail!("exec-action takes --share-heaps or --share-deps-heap, not both");
        }
        let spec = invocation.targets.first().cloned();
        let execution = ExecutionOptions::read(invocation)?;
        let max_heap = execution.max_heap;
        Ok(Self {
            cap,
            spec: spec.ok_or_else(|| anyhow::anyhow!("exec-action requires SPEC-SHA256"))?,
            result: invocation.value("result").map(PathBuf::from),
            cached_spec: invocation.value("spec-file").map(PathBuf::from),
            blobs: invocation
                .options
                .get_many::<String>("blob-file")
                .into_iter()
                .flatten()
                .map(PathBuf::from)
                .collect(),
            inline_log: invocation.flag("inline-log"),
            heaps: if invocation.flag("share-deps-heap") {
                HeapSharing::Deps
            } else if invocation.flag("share-heaps") {
                HeapSharing::All
            } else {
                HeapSharing::Off
            },
            cache_root,
            cache_url: invocation.value("remote-cache").cloned(),
            max_heap,
            cooperation: execution.cooperation,
        })
    }
}

fn run(options: Options) -> Result<()> {
    let started = Instant::now();
    let started_ms = now_ms();
    let cache_dir = &options.cache_root;
    let root = ActionRoot::new(cache_dir)?;
    let reset_ms = now_ms().saturating_sub(started_ms);
    let log_path = root.path.join(RUN_LOG);
    let cancel = Arc::new(Cancellation::default());
    let signal = cancel.clone();
    let interrupt = Interrupt::install(move || signal.stop())?;
    let mut result = ActionResult::new(options.spec.clone(), None, ResultStatus::Built);
    result.phases_ms.insert("started".to_owned(), started_ms);
    result.phases_ms.insert("reset".to_owned(), reset_ms);
    let cap_started = now_ms();
    options.cap.sweep(cache_dir, false);
    result
        .phases_ms
        .insert("cap".to_owned(), now_ms().saturating_sub(cap_started));
    let mut publications = WorkerPublications::default();
    let cache = open_cache("exec-action", options.cache_url.as_deref());
    let outcome = match &cache {
        Ok(cache) => {
            let files = WorkerFiles::new(&root.path, cache, cache_dir, &cancel, &root.resident);
            let mut outcome = execute(&options, &files, &mut result, &mut publications);
            if interrupt.stopped() {
                outcome = Err(fail(ActionFailure::Unavailable, "interrupted"));
            }
            if log_path.is_file() {
                outcome = publish_action_log(&options, cache, &log_path, &mut result, outcome);
            }
            if !interrupt.stopped() && outcome.is_err() {
                publications.publish_before_result(cache, &mut result);
            }
            outcome
        }
        Err(error) => Err(anyhow::anyhow!("{error:#}")),
    };
    result.status = record_outcome(&mut result, outcome);
    if let Some(rebuilt) = result.phases_ms.get_mut("rebuilt") {
        *rebuilt = u64::from(result.status == ResultStatus::Built);
    }
    result.max_heap_mb = options.max_heap.map(|heap| u64::from(heap.get()));
    result.wall_ms = u64::try_from(started.elapsed().as_millis()).ok();
    result.phases_ms.insert("finished".to_owned(), now_ms());
    if let Some(path) = options.result {
        write_atomic(&path, &result.to_string())?;
    } else {
        print!("{result}");
    }
    let reported = Instant::now();
    if let Ok(cache) = &cache {
        let mut reads = 0;
        publications.publish(cache, &mut reads);
    }
    remove_worker_tree(&cache_dir.join("checkpoints"))?;
    drop(root);
    post_result(cache_dir, &options.cap, &interrupt, reported);
    match result.status {
        ResultStatus::Built | ResultStatus::Cached => Ok(()),
        ResultStatus::Failed(kind) => Err(ReportedFailure(kind).into()),
    }
}

fn record_outcome(result: &mut ActionResult, outcome: Result<ResultStatus>) -> ResultStatus {
    let error = match outcome {
        Ok(status) => return status,
        Err(error) => error,
    };
    let known = error.downcast_ref::<Failure>();
    let kind = known.map_or(ActionFailure::Internal, |failure| failure.kind);
    result.memory_cause = known
        .and_then(|failure| failure.memory_cause)
        .map(str::to_owned);
    if let Some(failure) = known {
        result.missing.clone_from(&failure.missing);
    }
    eprintln!("holbuild: exec-action failed: {error:#}");
    result.detail = Some(format!("{error:#}"));
    ResultStatus::Failed(kind)
}

fn post_result(cache: &Path, cap: &WorkerCap, interrupt: &Interrupt, reported: Instant) {
    let lock_path = cache.join("post-result.lock");
    let status = loop {
        if interrupt.stopped() {
            break "cancelled";
        }
        match RecordLock::try_exclusive(&lock_path) {
            Ok(Some(_lock)) => {
                cap.sweep(cache, true);
                break if interrupt.stopped() {
                    "cancelled"
                } else {
                    "unscheduled"
                };
            }
            Ok(None) if reported.elapsed() < POST_RESULT_BUDGET => {
                thread::sleep(Duration::from_millis(100));
            }
            Ok(None) => {
                eprintln!(
                    "holbuild: warning: the previous action's work after its result still runs: skipping the cache sweep and the module writer"
                );
                break "busy";
            }
            Err(error) => {
                eprintln!(
                    "holbuild: warning: could not lock {}: {error}",
                    lock_path.display()
                );
                break "unscheduled";
            }
        }
    };
    eprintln!(
        "holbuild: exec-action after the result (ms): {} modules_ms=0 modules_installed=0/0 modules_probed=0 modules_fetched=0 modules_published=0 modules_writer=none:{status}",
        reported.elapsed().as_millis()
    );
}

fn action_lock(cache: &Path) -> Result<RecordLock> {
    fs::create_dir_all(cache)?;
    Ok(RecordLock::exclusive(&cache.join("action.lock"))?)
}

struct ActionRoot {
    path: PathBuf,
    resident: Mutex<Resident>,
    _lock: RecordLock,
}

impl ActionRoot {
    fn new(cache: &Path) -> Result<Self> {
        let lock = action_lock(cache)?;
        let path = cache.join("action");
        let checkpoints = cache.join("checkpoints");
        let resident = Mutex::new(Resident::take(&path)?);
        remove_worker_tree(&checkpoints)?;
        fs::create_dir(checkpoints)?;
        Ok(Self {
            path,
            resident,
            _lock: lock,
        })
    }
}

impl Drop for ActionRoot {
    fn drop(&mut self) {
        let resident = self.resident.get_mut().expect("action resident");
        let cleared = if resident.kept() {
            resident.clear_writable()
        } else {
            remove_worker_tree(&self.path)
        };
        if let Err(error) = cleared {
            eprintln!(
                "holbuild: warning: could not remove action root {}: {error}",
                self.path.display()
            );
        }
    }
}

pub(crate) fn remove_worker_tree(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => clear_action_root(path),
        Ok(_) => fs::remove_file(path),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn clear_action_root(path: &Path) -> io::Result<()> {
    match fs::remove_dir_all(path) {
        Err(error) if error.kind() == io::ErrorKind::PermissionDenied => {
            make_owner_accessible(path)?;
            fs::remove_dir_all(path)
        }
        result => result,
    }
}

fn make_owner_accessible(path: &Path) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_dir() {
        return Ok(());
    }
    let mode = metadata.permissions().mode();
    if mode & 0o700 != 0o700 {
        fs::set_permissions(path, fs::Permissions::from_mode(mode | 0o700))?;
    }
    for entry in fs::read_dir(path)? {
        make_owner_accessible(&entry?.path())?;
    }
    Ok(())
}

fn private_environment(root: &Path) -> Result<Vec<(OsString, OsString)>> {
    let home = root.join(".holbuild/sandbox-home");
    let tmp = home.join("tmp");
    fs::create_dir_all(&tmp)?;
    let mut environment: Vec<_> = [
        ("HOLBUILD_ACTION_ROOT", root),
        ("HOME", &home),
        ("XDG_CACHE_HOME", &home),
        ("TMPDIR", &tmp),
        ("TMP", &tmp),
        ("TEMP", &tmp),
    ]
    .into_iter()
    .map(|(name, path)| (name.into(), path.as_os_str().to_owned()))
    .collect();
    if let Some(value) = std::env::var_os("HOLBUILD_CHECKPOINT_EVERY_CONTEXT") {
        environment.push(("HOLBUILD_CHECKPOINT_EVERY_CONTEXT".into(), value));
    }
    Ok(environment)
}

fn execute(
    options: &Options,
    files: &WorkerFiles<'_>,
    result: &mut ActionResult,
    publications: &mut WorkerPublications,
) -> Result<ResultStatus> {
    let cache = files.cache;
    let cache_dir = files.local.root;
    let root = files.root;
    if crate::project::offline() {
        bail!("offline: cannot execute a remote action");
    }
    files.seed(&options.blobs)?;
    let spec = read_spec(options, cache, root)?;
    result.input_key = Some(spec::key(&spec).to_owned());
    spec::validate(&spec)?;
    trust::require(&spec.toolchain, cache_dir)?;
    let holbuild_core::SpecIdentity::Run { run_key } = &spec.identity else {
        result.phases_ms.insert("rebuilt".to_owned(), 0);
        return theory::execute(&spec, options, files, result, publications);
    };
    files
        .resident
        .lock()
        .expect("action resident")
        .discard_root()?;
    let plan = RunPlan::read(&spec, run_key)?;
    if cached_run(cache, run_key, &plan.outputs)? {
        return Ok(ResultStatus::Cached);
    }
    let toolchain = worker_toolchain(&spec.toolchain, files)?;
    if plan.toolchain_key != toolchain.action_key {
        return Err(fail(
            ActionFailure::Toolchain,
            "the toolchain's identity does not match the run text",
        ));
    }
    let stage = RunStage::create(root)?;
    stage.execute(&plan, &toolchain.holdir, options, cache, files, result)?;
    result.phases_ms.insert("publishstart".to_owned(), now_ms());
    let publication = stage.publish(&plan, run_key, cache);
    result.phases_ms.insert("publishend".to_owned(), now_ms());
    publication
}

fn worker_toolchain(spec: &SpecToolchain, files: &WorkerFiles<'_>) -> Result<Toolchain> {
    let source = GitDependency {
        git: spec.git.clone(),
        rev: spec.rev.clone(),
    };
    let mut environment: Vec<_> = std::env::vars_os()
        .filter(|(name, _)| {
            let name = name.to_string_lossy();
            !name.starts_with("HOLBUILD_REMOTE_") && !name.starts_with("REMOTE_EXEC_")
        })
        .collect();
    environment.extend(private_environment(files.root)?);
    Toolchain::ensure_for_action(&source, files.local.root, files.cache, environment)
        .map_err(|error| fail(ActionFailure::Toolchain, error.to_string()))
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

fn publish_action_log(
    options: &Options,
    cache: &CacheClient,
    path: &Path,
    result: &mut ActionResult,
    outcome: Result<ResultStatus>,
) -> Result<ResultStatus> {
    result.phases_ms.insert("logstart".to_owned(), now_ms());
    let failure = outcome
        .as_ref()
        .err()
        .and_then(|error| error.downcast_ref::<Failure>());
    let final_failure = failure.is_some_and(|failure| failure.kind.is_final());
    if let Some(failure) = failure
        && let Ok(mut log) = fs::OpenOptions::new().append(true).open(path)
    {
        writeln!(log, "\nholbuild: exec-action failed: {failure}").ok();
    }
    let published = publish_log(cache, path, options.inline_log && final_failure);
    result.phases_ms.insert("logend".to_owned(), now_ms());
    match published {
        Ok(log) => {
            result.log = log;
            if final_failure && result.log.is_none() {
                return Err(fail(
                    ActionFailure::Publish,
                    format!(
                        "could not upload the build log of a {} failure",
                        failure.expect("a final failure").kind
                    ),
                ));
            }
        }
        Err(error) if final_failure => {
            return Err(fail(
                ActionFailure::Publish,
                format!("could not upload the build log: {error:#}"),
            ));
        }
        Err(error) => eprintln!("holbuild: warning: could not publish the action log: {error:#}"),
    }
    outcome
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

#[derive(Debug)]
pub(crate) struct ReportedFailure(ActionFailure);

impl ReportedFailure {
    pub(crate) fn code(&self) -> u8 {
        match self.0 {
            kind if kind.is_final() => 1,
            ActionFailure::Memory => 2,
            ActionFailure::SpecRejected => 4,
            _ => 3,
        }
    }
}

impl std::fmt::Display for ReportedFailure {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(out, "exec-action: {}", self.0)
    }
}

impl std::error::Error for ReportedFailure {}

#[derive(Debug)]
struct Failure {
    kind: ActionFailure,
    message: String,
    missing: Vec<MissingInput>,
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
        missing: Vec::new(),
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
        missing: vec![MissingInput {
            kind: MissingKind::Blob,
            key,
        }],
        memory_cause: None,
    }
    .into()
}

fn missing_theory(key: String) -> anyhow::Error {
    Failure {
        kind: ActionFailure::InputMissing,
        message: format!("the remote cache is missing theory {key}"),
        memory_cause: None,
        missing: vec![MissingInput {
            kind: MissingKind::Theory,
            key,
        }],
    }
    .into()
}

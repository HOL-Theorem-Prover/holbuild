use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction, file_sha256, sha256_hex};
use uuid::Uuid;

use crate::cancellation::Cancellation;
use crate::deps_checkpoint::DepsCheckpoint;
use crate::local_heap::{StateFamily, place_heap};
use crate::prelude::sml_string;
use crate::shared_prefix::{PrefixUpload, Resident, SharedPrefix};
use crate::shared_restore::{RestorePhases, Step};
use crate::toolchain::Toolchain;

const HEAP: &str = "holbuild-shared-heap-v1";
const CLAIM: &str = "holbuild-shared-heap-claim-v1";
const REVALIDATE: CacheRead = CacheRead {
    required: true,
    revalidate: true,
};
const ACTIVE: u64 = 300;
const UPLOAD: u64 = 125;
const WAIT: Duration = Duration::from_secs(60);
const POLL: Duration = Duration::from_millis(500);

pub(crate) struct SharedHeap<'a> {
    remote: &'a CacheClient,
    store: PathBuf,
    theory: &'a str,
    key: String,
    claim: String,
}

pub(crate) enum HeapLookup {
    Missing,
    Stale(String),
    Hit(Resident),
}

pub(crate) struct HeapPublication {
    path: PathBuf,
    hash: String,
    store: PathBuf,
    theory: String,
    key: String,
    claim: String,
    replace: Option<String>,
}

impl SharedHeap<'_> {
    pub(crate) fn new<'a>(
        remote: &'a CacheClient,
        store: &Path,
        theory: &'a str,
        root: &Path,
        toolchain: &Toolchain,
        deps: &str,
        loads: &[String],
    ) -> Result<SharedHeap<'a>> {
        let loads = loads
            .iter()
            .map(|name| format!("HolbuildRuntime.load {};", sml_string(name)));
        let preload = crate::kv::render(&loads.collect::<Vec<_>>());
        let os = crate::toolchain_archive::platform_value("uname", "-s");
        let arch = crate::toolchain_archive::platform_value("uname", "-m");
        let libc = crate::toolchain_archive::platform_value("getconf", "GNU_LIBC_VERSION");
        let platform = format!("{os} {arch} {libc}");
        let key = sha256_hex(format!(
            "{HEAP}\ndeps-key={deps}\npreload={}\ntoolchain-exact={}\nholdir={}\naction-root={}\nplatform={platform}\nruntime={}\n",
            sha256_hex(preload),
            toolchain.exact_key()?,
            toolchain.holdir.canonicalize()?.display(),
            root.canonicalize()?.display(),
            crate::plan::heap_runtime_key()?,
        ));
        let claim = sha256_hex(format!("{CLAIM}\nheap={key}\n"));
        Ok(SharedHeap {
            remote,
            store: store.join("checkpoint-store"),
            theory,
            key,
            claim,
        })
    }

    pub(crate) fn prefix<'a>(
        &'a self,
        root: PathBuf,
        package: &str,
        path: &str,
        phases: &'a RestorePhases,
    ) -> SharedPrefix<'a> {
        SharedPrefix::new(
            self.remote,
            &self.store,
            root,
            &self.key,
            package,
            path,
            phases,
        )
    }

    fn live_claim(&self, owner: &str, seconds: u64) -> Result<bool> {
        Ok(self
            .remote
            .get_action(&self.claim, REVALIDATE, |_| true)?
            .and_then(|entry| Claim::parse(&entry.manifest))
            .is_some_and(|claim| claim.active(owner, seconds, now())))
    }

    fn heap(&self) -> Result<Option<RemoteAction>> {
        Ok(self
            .remote
            .get_action(&self.key, REVALIDATE, |entry| heap_blob(entry).is_some())?)
    }

    fn await_upload(
        &self,
        cancel: &Cancellation,
        deadline: Instant,
        phases: &RestorePhases,
    ) -> Result<(Option<RemoteAction>, &'static str)> {
        let mut waited = false;
        while self.live_claim("", UPLOAD)? {
            cancel.check()?;
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Ok((None, "wait-timeout"));
            }
            thread::sleep(POLL.min(remaining));
            if let Some(heap) = phases.measure(Step::Probe, || self.heap())? {
                return Ok((Some(heap), "wait-hit"));
            }
            waited = true;
        }
        let entry = phases.measure(Step::Probe, || self.heap())?;
        let status = match (waited, entry.is_some()) {
            (false, true) => "hit",
            (false, false) => "miss",
            (true, true) => "wait-hit",
            (true, false) => "wait-miss",
        };
        Ok((entry, status))
    }

    pub(crate) fn restore(
        &self,
        checkpoint: &DepsCheckpoint,
        base: &Path,
        cancel: &Cancellation,
        phases: &RestorePhases,
    ) -> Result<HeapLookup> {
        let (entry, status) = self.await_upload(cancel, Instant::now() + WAIT, phases)?;
        self.report("lookup", status, 0);
        let Some(blob) = entry.as_ref().and_then(heap_blob) else {
            return Ok(HeapLookup::Missing);
        };
        let hash = blob.digest();
        let family = StateFamily::open(&self.store, hash)?;
        let path = family.blob(hash);
        if file_sha256(&path).is_ok_and(|actual| actual == hash) {
            phases.store_hit();
        } else {
            let fetched = phases.measure(Step::Fetch, || {
                phases.measure(Step::Heap, || {
                    self.remote.fetch_blob(hash, Some(blob.size()), &path)
                })
            })?;
            if !fetched {
                eprintln!(
                    "holbuild: warning: the cache lost blob {hash} of shared entry {}",
                    self.key
                );
                return Ok(HeapLookup::Stale(hash.to_owned()));
            }
            phases.downloaded(blob.size(), true);
        }
        if phases.measure(Step::ModuleCheck, || {
            crate::saved_state::has_external_modules(&path)
        })? {
            return Ok(HeapLookup::Stale(hash.to_owned()));
        }
        if !DepsCheckpoint::matches_parent(&path, base) {
            return Ok(HeapLookup::Stale(hash.to_owned()));
        }
        phases.measure(Step::Place, || checkpoint.place_shared(&family, hash))?;
        println!("restored shared deps-loaded heap {hash}");
        Ok(HeapLookup::Hit(Resident {
            path: checkpoint.path.clone(),
            blob: blob.clone(),
            _family: Some(Arc::new(family)),
        }))
    }

    pub(crate) fn captured(
        &self,
        checkpoint: &DepsCheckpoint,
        captured: Option<String>,
        replace: Option<String>,
        target: bool,
    ) -> Option<HeapPublication> {
        if !target {
            self.report("publish", "non-target", 0);
            return None;
        }
        let hash = captured.filter(|_| checkpoint.marked())?;
        Some(HeapPublication {
            path: checkpoint.path.clone(),
            hash,
            store: self.store.clone(),
            theory: self.theory.to_owned(),
            key: self.key.clone(),
            claim: self.claim.clone(),
            replace,
        })
    }

    fn report(&self, phase: &str, status: &str, checkpoints: u64) {
        let extra = if phase == "publish" {
            format!(" checkpoints={checkpoints}")
        } else {
            String::new()
        };
        eprintln!(
            "holbuild shared-heap {phase} theory={} heap={} result={status}{extra}",
            self.theory, self.key
        );
    }
}

impl HeapPublication {
    pub(crate) fn publish(
        self,
        remote: &CacheClient,
        checkpoints: Option<PrefixUpload>,
        reads: &mut u64,
    ) -> u64 {
        let heap = SharedHeap {
            remote,
            store: self.store.clone(),
            theory: &self.theory,
            key: self.key.clone(),
            claim: self.claim.clone(),
        };
        match self.upload(&heap) {
            Ok(status) => {
                let count = checkpoints.map_or(0, |checkpoints| {
                    checkpoints.publish(remote, reads).unwrap_or_else(|error| {
                        eprintln!(
                            "holbuild: warning: could not publish shared checkpoints: {error:#}"
                        );
                        0
                    })
                });
                heap.report("publish", status, count);
                count
            }
            Err(error) => {
                heap.report("publish", "failed", 0);
                eprintln!(
                    "holbuild: warning: could not publish the shared deps-loaded heap: {error:#}"
                );
                0
            }
        }
    }

    fn upload(&self, heap: &SharedHeap<'_>) -> Result<&'static str> {
        if self.present(heap)? {
            return Ok("present");
        }
        let owner = Uuid::new_v4().simple().to_string();
        let claim = Claim { owner, time: now() };
        if heap.live_claim(&claim.owner, ACTIVE)? {
            return Ok("skipped-claimed");
        }
        let record = claim.record();
        if !heap.remote.put_action(&heap.claim, &record)? {
            return Ok("failed");
        }
        let outcome = self.upload_claimed(heap, &record);
        if owns(heap, &record).unwrap_or(false) {
            let released = Claim { time: 0, ..claim };
            let _ = heap.remote.put_action(&heap.claim, &released.record());
        }
        outcome
    }

    fn present(&self, heap: &SharedHeap<'_>) -> Result<bool> {
        Ok(heap.heap()?.as_ref().is_some_and(|entry| {
            heap_blob(entry).is_some_and(|blob| self.replace.as_deref() != Some(blob.digest()))
        }))
    }

    fn upload_claimed(&self, heap: &SharedHeap<'_>, claim: &RemoteAction) -> Result<&'static str> {
        if self.present(heap)? {
            return Ok("present");
        }
        fs::create_dir_all(&heap.store)?;
        let snapshot = tempfile::tempdir_in(&heap.store)?;
        let path = snapshot.path().join("deps_loaded.save");
        if !self.path.symlink_metadata()?.is_file() {
            return Ok("refused");
        }
        fs::copy(&self.path, &path)?;
        if file_sha256(&path)? != self.hash {
            eprintln!(
                "holbuild: warning: not publishing the shared deps-loaded heap: it isn't the one the preload saved"
            );
            return Ok("refused");
        }
        if !heap.remote.put_blob(&self.hash, &path)? {
            return Ok("failed");
        }
        if !owns(heap, claim)? {
            return Ok("claim-lost");
        }
        let record = RemoteAction {
            manifest: format!("{HEAP}\nblob={} heap\n", self.hash),
            blobs: vec![CacheBlob::new(self.hash.clone(), path.metadata()?.len())?],
        };
        if !heap.remote.put_action(&heap.key, &record)? {
            return Ok("failed");
        }
        if heap
            .heap()?
            .is_none_or(|entry| entry.manifest != record.manifest)
        {
            return Ok("failed");
        }
        let family = StateFamily::open(&heap.store, &self.hash)?;
        place_heap(&path, &family.blob(&self.hash))?;
        Ok("published")
    }
}

fn heap_blob(entry: &RemoteAction) -> Option<&CacheBlob> {
    let (header, row) = entry
        .manifest
        .lines()
        .next()
        .zip(entry.manifest.lines().nth(1))?;
    if header != HEAP {
        return None;
    }
    let hash = row.strip_prefix("blob=")?.strip_suffix(" heap")?;
    entry.blobs.iter().find(|blob| blob.digest() == hash)
}

fn owns(heap: &SharedHeap<'_>, claim: &RemoteAction) -> Result<bool> {
    Ok(heap
        .remote
        .get_action(&heap.claim, REVALIDATE, |_| true)?
        .is_some_and(|entry| entry.manifest == claim.manifest))
}

struct Claim {
    owner: String,
    time: u64,
}

impl Claim {
    fn parse(text: &str) -> Option<Self> {
        let mut lines = text.lines();
        if lines.next()? != CLAIM {
            return None;
        }
        let owner = lines.next()?.strip_prefix("owner=")?.to_owned();
        let time = lines.next()?.strip_prefix("time=")?.parse().ok()?;
        lines.next().is_none().then_some(Self { owner, time })
    }

    fn record(&self) -> RemoteAction {
        RemoteAction {
            manifest: format!("{CLAIM}\nowner={}\ntime={}\n", self.owner, self.time),
            blobs: Vec::new(),
        }
    }

    fn active(&self, owner: &str, seconds: u64, now: u64) -> bool {
        self.owner != owner
            && self.time != 0
            && self.time <= now + 60
            && now.saturating_sub(self.time) < seconds
    }
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub(crate) struct Capture {
    request: PathBuf,
    checkpoint: PathBuf,
    base: PathBuf,
    digest: Mutex<Option<String>>,
}

impl Capture {
    pub(crate) fn new(checkpoint: &DepsCheckpoint, base: PathBuf) -> Self {
        Self {
            request: checkpoint.path.with_added_extension("capture"),
            checkpoint: checkpoint.path.clone(),
            base,
            digest: Mutex::default(),
        }
    }

    pub(crate) fn script(&self) -> String {
        let path = sml_string(&self.request.to_string_lossy());
        format!(
            "val _ = (TextIO.closeOut (TextIO.openOut {path}); while OS.FileSys.access ({path}, []) do OS.Process.sleep (Time.fromMilliseconds 5));\n"
        )
    }

    pub(crate) fn digest(&self) -> Option<String> {
        self.digest.lock().expect("deps heap capture").take()
    }

    pub(crate) fn resident(&self) -> Option<Resident> {
        let hash = self.digest.lock().expect("deps heap capture").clone()?;
        let size = self.checkpoint.metadata().ok()?.len();
        Some(Resident {
            path: self.checkpoint.clone(),
            blob: CacheBlob::new(hash, size).ok()?,
            _family: None,
        })
    }

    pub(crate) fn run<T: Send>(
        &self,
        cancel: &Cancellation,
        child: impl FnOnce() -> T + Send,
    ) -> T {
        thread::scope(|scope| {
            let child = scope.spawn(child);
            while !child.is_finished() && !self.request.exists() {
                thread::sleep(Duration::from_millis(10));
            }
            let captured = self.take(cancel).unwrap_or_else(|error| {
                eprintln!("holbuild: warning: not sharing the deps-loaded heap: {error:#}");
                None
            });
            *self.digest.lock().expect("deps heap capture") = captured;
            child.join().expect("the HOL supervisor did not panic")
        })
    }

    fn take(&self, cancel: &Cancellation) -> Result<Option<String>> {
        if !self.request.exists() {
            return Ok(None);
        }
        let snapshot = self.snapshot();
        if let Err(error) = fs::remove_file(&self.request)
            && error.kind() != io::ErrorKind::NotFound
        {
            cancel.stop();
            return Err(error).context("could not release the checkpoint capture");
        }
        snapshot
    }

    fn snapshot(&self) -> Result<Option<String>> {
        if !self
            .checkpoint
            .symlink_metadata()
            .is_ok_and(|info| info.is_file())
        {
            return Ok(None);
        }
        if !crate::saved_state::has_external_modules(&self.checkpoint)?
            && DepsCheckpoint::matches_parent(&self.checkpoint, &self.base)
        {
            return Ok(Some(file_sha256(&self.checkpoint)?));
        }
        Ok(None)
    }
}

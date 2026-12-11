use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Write as _};
use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use anyhow::{Context, Result, bail};
use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction, file_sha256, sha256_hex};
use tempfile::NamedTempFile;

use crate::execution_options::timeout_text;
use crate::files::{copy_atomic, read_optional, write_atomic};
use crate::fs_cache::{CacheEntry, FileCache, retired, touch};
use crate::status::Mode;
use crate::theory_manifest::{DAT_TOKEN, TheoryManifest, extra_role, transient_stage_mldep};

use crate::theory_manifest::TheoryMetadata;

pub(crate) struct TheoryCache<'a> {
    local: FileCache<'a>,
    remote: Option<&'a CacheClient>,
    trace: bool,
    mode: Mode,
    demand: Mutex<BTreeSet<String>>,
    remote_hits: Mutex<BTreeSet<String>>,
    restore_warned: AtomicBool,
}

pub(crate) struct ExtraOutput<'a> {
    pub(crate) declaration: &'a str,
    pub(crate) path: &'a Path,
}

pub(crate) struct RestoredTheory {
    pub(crate) source: String,
    pub(crate) manifest: TheoryManifest,
}

type ReplaceResident<'a> = &'a dyn Fn(&RemoteAction) -> Result<bool>;

struct WorkerManifests {
    local_text: String,
    local: TheoryManifest,
    remote: TheoryManifest,
}

pub(crate) struct TheoryFiles<'a> {
    pub(crate) sig: &'a Path,
    pub(crate) sml: &'a Path,
    pub(crate) dat: &'a Path,
    pub(crate) trace: &'a Path,
    pub(crate) extra: Option<&'a [ExtraOutput<'a>]>,
}

pub(crate) struct TheoryPolicy {
    pub(crate) timeout: Option<f64>,
    pub(crate) allow_timeout_discrepancy: bool,
    pub(crate) require_trace: bool,
    pub(crate) required: bool,
}

impl<'a> TheoryCache<'a> {
    pub(crate) fn new(root: &'a Path, remote: Option<&'a CacheClient>) -> Self {
        let trace = matches!(
            std::env::var("HOLBUILD_CACHE_TRACE").as_deref(),
            Ok("1" | "true" | "yes")
        );
        Self {
            local: FileCache { root },
            remote,
            trace,
            mode: Mode::Normal,
            demand: Mutex::default(),
            remote_hits: Mutex::default(),
            restore_warned: AtomicBool::new(false),
        }
    }

    pub(crate) fn with_mode(mut self, mode: Mode) -> Self {
        self.mode = mode;
        self
    }

    fn trace(&self, message: impl std::fmt::Display) {
        if self.trace {
            self.mode.message_stdout(message).ok();
        }
    }

    pub(crate) fn blob(&self, digest: &str) -> std::path::PathBuf {
        self.local.blob(digest)
    }

    pub(crate) fn was_hydrated(&self, key: &str) -> bool {
        self.remote_hits
            .lock()
            .expect("remote cache hits")
            .contains(key)
    }

    pub(crate) fn has_remote(&self) -> bool {
        self.remote.is_some()
    }

    pub(crate) fn with_cpu_pressure<T>(&self, build: impl FnOnce() -> T) -> T {
        let before = self.trace.then(cpu_pressure).flatten();
        let result = build();
        if let Some(before) = before
            && let Some(after) = cpu_pressure()
        {
            let delta = after.saturating_sub(before);
            eprintln!("holbuild: system cpu pressure some delta: {delta}us");
        }
        result
    }

    pub(crate) fn tracing(&self) -> bool {
        self.trace
    }

    pub(crate) fn local_verdict(
        &self,
        key: &str,
        policy: &TheoryPolicy,
        files: &TheoryFiles<'_>,
        validate: impl FnOnce(&Path) -> Result<()>,
    ) -> bool {
        self.verified_local(key, policy, |manifest| files.check(manifest))
            .is_some_and(|manifest| validate(&self.local.blob(&manifest.blobs["dat"])).is_ok())
    }

    pub(crate) fn verified_local(
        &self,
        key: &str,
        policy: &TheoryPolicy,
        check: impl FnOnce(&TheoryManifest) -> Result<()>,
    ) -> Option<TheoryManifest> {
        fs::read_to_string(self.local.action(key).join("manifest"))
            .ok()
            .filter(|text| !retired(key, text))
            .and_then(|text| TheoryManifest::parse(&text, key).ok())
            .filter(|manifest| {
                policy.check(manifest).is_ok()
                    && check(manifest).is_ok()
                    && manifest.blobs.values().all(|digest| {
                        file_sha256(&self.local.blob(digest)).is_ok_and(|hash| hash == *digest)
                    })
            })
    }

    pub(crate) fn prefetch_started(&self, count: usize) {
        if self.trace {
            eprintln!("holbuild: remote cache prefetch threads: {count}");
        }
    }

    pub(crate) fn prefetch(
        &self,
        key: &str,
        policy: &TheoryPolicy,
        transport: Option<&CacheClient>,
    ) {
        let Some(remote) = transport.or(self.remote) else {
            return;
        };
        let claimed = || self.demand.lock().expect("cache demand").contains(key);
        if claimed() || self.local.action(key).join("manifest").is_file() {
            return;
        }
        let accept = |record: &RemoteAction| {
            TheoryManifest::parse(&record.manifest, key)
                .is_ok_and(|manifest| policy.check(&manifest).is_ok())
        };
        if self
            .hydrate(remote, key, CacheRead::default(), accept, true)
            .is_ok_and(|entry| entry.is_some())
            && self.trace
        {
            eprintln!("holbuild: remote cache prefetched: {key}");
        }
    }

    pub(crate) fn available(
        &self,
        key: &str,
        policy: &TheoryPolicy,
        files: &TheoryFiles<'_>,
    ) -> bool {
        self.checked(key, policy.required, |manifest| {
            policy.check(manifest)?;
            files.check(manifest)
        })
        .is_ok_and(|entry| {
            entry.is_some_and(|entry| {
                entry
                    .blobs
                    .iter()
                    .all(|blob| self.local.blob(blob).is_file())
            })
        })
    }

    pub(crate) fn restore(
        &self,
        key: &str,
        subject: &str,
        policy: &TheoryPolicy,
        files: &TheoryFiles<'_>,
        validate: impl Fn(&Path) -> Result<()>,
    ) -> Result<Option<TheoryMetadata>> {
        Ok(self
            .restore_entry(key, subject, policy, files, validate)?
            .map(|entry| entry.manifest.metadata))
    }

    pub(crate) fn restore_entry(
        &self,
        key: &str,
        subject: &str,
        policy: &TheoryPolicy,
        files: &TheoryFiles<'_>,
        validate: impl Fn(&Path) -> Result<()>,
    ) -> Result<Option<RestoredTheory>> {
        self.demand
            .lock()
            .expect("cache demand")
            .insert(key.to_owned());
        let choices = |manifest: &TheoryManifest| {
            policy.check(manifest)?;
            files.check(manifest)
        };
        let reject_parents = |entry: &CacheEntry| {
            self.trace(format_args!(
                "holbuild: cache miss: {subject} source/dependency key={key} (parent outputs differ)"
            ));
            self.local.drop_if_unchanged(key, &entry.text)?;
            self.retry_restore(key, policy.required, choices, files, &validate)
        };
        let outcome = match self.checked(key, policy.required, choices) {
            Ok(Some(entry)) => match self.install_entry(&entry, files, &validate) {
                Err(error) if error.is::<ParentMismatch>() => reject_parents(&entry),
                Err(error) if error.is::<InvalidLocalBlob>() && self.remote.is_some() => {
                    self.local.drop_if_unchanged(key, &entry.text)?;
                    self.retry_restore(key, policy.required, choices, files, &validate)
                }
                other => other.map(Some),
            },
            Ok(None) => {
                self.trace(format_args!(
                    "holbuild: cache miss: {subject} source/dependency key={key} (no manifest)"
                ));
                Ok(None)
            }
            Err(error) if disk_full(&error) => Err(error),
            Err(error) => {
                if let Some(entry) = self.local_with_mismatched_parents(key, &validate)? {
                    reject_parents(&entry)
                } else {
                    Err(error)
                }
            }
        };
        match outcome {
            Ok(Some(metadata)) => {
                touch(&self.local.action(key).join("manifest")).ok();
                self.trace(format_args!(
                    "holbuild: cache hit: {subject} source/dependency key={key}"
                ));
                Ok(Some(metadata))
            }
            Ok(None) => Ok(None),
            Err(error) if disk_full(&error) || policy.required => Err(error),
            Err(error) => {
                eprintln!("holbuild: warning: cache entry unusable for {subject}: {error:#}");
                Ok(None)
            }
        }
    }

    fn local_with_mismatched_parents(
        &self,
        key: &str,
        validate: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<Option<CacheEntry>> {
        let Some(text) = read_optional(&self.local.action(key).join("manifest"))? else {
            return Ok(None);
        };
        let Ok(manifest) = TheoryManifest::parse(&text, key) else {
            return Ok(None);
        };
        let digest = &manifest.blobs["dat"];
        let path = self.local.blob(digest);
        if file_sha256(&path).is_ok_and(|hash| hash == *digest) && validate(&path).is_err() {
            return CacheEntry::theory(key.to_owned(), text).map(Some);
        }
        Ok(None)
    }

    fn retry_restore(
        &self,
        key: &str,
        required: bool,
        accept: impl Fn(&TheoryManifest) -> Result<()>,
        files: &TheoryFiles<'_>,
        validate: impl Fn(&Path) -> Result<()>,
    ) -> Result<Option<RestoredTheory>> {
        let entry = read_optional(&self.local.action(key).join("manifest"))?
            .map(|text| checked_entry(key, text, &accept))
            .transpose()?;
        let entry = if entry.is_some() {
            entry
        } else if let Some(remote) = self.remote {
            let read = CacheRead {
                revalidate: true,
                required,
            };
            self.hydrate(
                remote,
                key,
                read,
                |record| checked_entry(key, record.manifest.clone(), &accept).is_ok(),
                false,
            )?
        } else {
            None
        };
        let Some(entry) = entry else {
            return Ok(None);
        };
        match self.install_entry(&entry, files, validate) {
            Err(error) if error.is::<ParentMismatch>() => {
                self.local.drop_if_unchanged(key, &entry.text)?;
                Ok(None)
            }
            result => result.map(Some),
        }
    }

    fn install_entry(
        &self,
        entry: &CacheEntry,
        files: &TheoryFiles<'_>,
        validate: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<RestoredTheory> {
        let manifest = TheoryManifest::parse(&entry.text, &entry.key)?;
        files.install(&self.local, &manifest, validate)?;
        Ok(RestoredTheory {
            source: sha256_hex(&entry.text),
            manifest,
        })
    }

    pub(crate) fn checked(
        &self,
        key: &str,
        required: bool,
        accept: impl Fn(&TheoryManifest) -> Result<()>,
    ) -> Result<Option<CacheEntry>> {
        crate::fs_cache::require_digest(key)?;
        let local = read_optional(&self.local.action(key).join("manifest"))?;
        if let Some(text) = local.as_deref()
            && let Some(dep) = transient_stage_mldep(text)
        {
            let change = if self.local.drop_if_unchanged(key, text)? {
                "deleted cache manifest"
            } else {
                "cache manifest not deleted because manifest changed"
            };
            bail!("cache manifest contains transient stage mldep: {dep}; {change}");
        }
        let local = local
            .filter(|text| !retired(key, text))
            .map(|text| checked_entry(key, text, &accept))
            .transpose();
        if matches!(local, Ok(Some(_))) {
            return local;
        }
        let Some(remote) = self.remote else {
            return local;
        };
        let valid =
            |record: &RemoteAction| checked_entry(key, record.manifest.clone(), &accept).is_ok();
        let policy = CacheRead {
            required,
            revalidate: false,
        };
        match self.hydrate(remote, key, policy, valid, false) {
            Ok(Some(entry)) => Ok(Some(entry)),
            Err(error) if required || disk_full(&error) => Err(error),
            Err(error)
                if error
                    .downcast_ref::<io::Error>()
                    .is_some_and(|error| error.kind() == io::ErrorKind::InvalidData) =>
            {
                eprintln!(
                    "holbuild: warning: remote cache entry unusable for {key}: Error \"{error:#}\""
                );
                local
            }
            Err(error) => {
                self.warn_restore(&error);
                local
            }
            Ok(None) => local,
        }
    }

    fn hydrate(
        &self,
        remote: &CacheClient,
        key: &str,
        policy: CacheRead,
        accept: impl Fn(&RemoteAction) -> bool,
        prefetch: bool,
    ) -> Result<Option<CacheEntry>> {
        let record = match remote.get_action_reporting_outages(key, policy, &accept) {
            Err(error) if !policy.required && error.kind() != io::ErrorKind::InvalidData => {
                self.warn_restore(&error);
                return Ok(None);
            }
            result => result?,
        };
        let Some(record) = record else {
            return Ok(None);
        };
        let entry = CacheEntry::theory(key.to_owned(), record.manifest)?;
        let tmp = self.local.root.join("blobs");
        fs::create_dir_all(&tmp)?;
        for digest in &entry.blobs {
            let path = self.local.blob(digest);
            if file_sha256(&path).is_ok_and(|hash| hash == *digest) {
                touch(&path)?;
                continue;
            }
            let size = record
                .blobs
                .iter()
                .find(|blob| blob.digest() == digest)
                .map(CacheBlob::size);
            let staged = NamedTempFile::new_in(&tmp)?.into_temp_path();
            if !remote
                .fetch_blob(digest, size, &staged)
                .with_context(|| format!("cannot fetch blob {digest}"))?
            {
                if !policy.revalidate {
                    return self.hydrate(
                        remote,
                        key,
                        CacheRead {
                            revalidate: true,
                            ..policy
                        },
                        accept,
                        prefetch,
                    );
                }
                return Err(MissingCacheBlob(digest.clone()).into());
            }
            self.local.publish_verified_blob(digest, staged)?;
        }
        let active = || {
            if prefetch && self.demand.lock().expect("cache demand").contains(key) {
                return false;
            }
            self.remote_hits
                .lock()
                .expect("remote cache hits")
                .insert(key.to_owned());
            true
        };
        if !self.local.put_if(&entry, active)? {
            return Ok(None);
        }
        if self.trace && !prefetch {
            eprintln!("holbuild: remote cache hydrated: {key}");
        }
        Ok(Some(entry))
    }

    fn warn_restore(&self, error: &dyn std::fmt::Display) {
        if !self.restore_warned.swap(true, Ordering::Relaxed) {
            eprintln!("holbuild: warning: remote cache restore failed: {error:#}");
        }
    }

    pub(crate) fn publish(
        &self,
        key: &str,
        subject: &str,
        files: &TheoryFiles<'_>,
        metadata: &TheoryMetadata,
    ) -> Result<()> {
        if let Err(error) = self.store(key, subject, files, metadata) {
            if disk_full(&error) {
                return Err(error);
            }
            eprintln!("holbuild: warning: could not publish cache entry for {subject}: {error:#}");
            return Ok(());
        }
        if let Some(remote) = self.remote
            && let Err(error) = fs::read_to_string(self.local.action(key).join("manifest"))
                .map_err(anyhow::Error::from)
                .and_then(|text| self.publish_remote(remote, key, text))
        {
            eprintln!("holbuild: warning: could not publish remote cache entry {key}: {error:#}");
        }
        Ok(())
    }

    pub(crate) fn alias(&self, old_key: &str, new_key: &str) {
        if let Err(error) = self.alias_entry(old_key, new_key) {
            eprintln!("holbuild: warning: could not alias cache entry: {error:#}");
        }
    }

    pub(crate) fn publish_worker_outline(
        &self,
        key: &str,
        subject: &str,
        files: &TheoryFiles<'_>,
        metadata: &TheoryMetadata,
        remote: &CacheClient,
    ) -> Result<()> {
        if let Some(text) = read_optional(&self.local.action(key).join("manifest"))? {
            self.local.drop_if_unchanged(key, &text)?;
        }
        self.store(key, subject, files, metadata)?;
        let text = fs::read_to_string(self.local.action(key).join("manifest"))?;
        let manifest = TheoryManifest::parse(&text, key)?;
        let record = self.upload_entry_blobs(text, &manifest, |digest, _, path| {
            Ok(remote.put_blob(digest, path)?)
        })?;
        if let Some(record) = record
            && remote.put_action(key, &record)?
        {
            return Ok(());
        }
        bail!("the remote cache refused its entry")
    }

    pub(crate) fn publish_worker(
        &self,
        key: &str,
        subject: &str,
        files: &TheoryFiles<'_>,
        metadata: &TheoryMetadata,
        validate: impl FnOnce(&Path) -> Result<()>,
        replace: ReplaceResident<'_>,
    ) -> Result<()> {
        if let Some(entry) = self.local_with_mismatched_parents(key, validate)? {
            self.local.drop_if_unchanged(key, &entry.text)?;
        }
        self.store(key, subject, files, metadata)?;
        if let Some(remote) = self.remote {
            let local = fs::read_to_string(self.local.action(key).join("manifest"))?;
            self.publish_remote_with(remote, key, local, Some(replace))?;
        }
        Ok(())
    }

    pub(crate) fn forget_input(&self, key: &str) -> Result<()> {
        if let Some(text) = read_optional(&self.local.action(key).join("manifest"))? {
            self.local.drop_if_unchanged(key, &text)?;
        }
        Ok(())
    }

    fn alias_entry(&self, old_key: &str, new_key: &str) -> Result<()> {
        crate::fs_cache::require_digest(old_key)?;
        let Some(text) = read_optional(&self.local.action(old_key).join("manifest"))? else {
            return Ok(());
        };
        let manifest = TheoryManifest::parse(&text, old_key)?;
        let entry = CacheEntry::theory(new_key.to_owned(), manifest.render(new_key))?;
        let dest = self.local.action(new_key).join("manifest");
        if dest.exists()
            || !entry.blobs.iter().all(|digest| {
                file_sha256(&self.local.blob(digest)).is_ok_and(|hash| hash == *digest)
            })
        {
            return Ok(());
        }
        if self.local.put_if(&entry, || !dest.exists())?
            && let Some(remote) = self.remote
        {
            self.publish_remote(remote, new_key, entry.text)?;
        }
        Ok(())
    }

    fn store(
        &self,
        key: &str,
        subject: &str,
        files: &TheoryFiles<'_>,
        metadata: &TheoryMetadata,
    ) -> Result<()> {
        let tmp = self.local.root.join("blobs");
        fs::create_dir_all(&tmp)?;
        let mut sml = NamedTempFile::new_in(tmp)?;
        let path = files.dat.to_string_lossy();
        let code = fs::read_to_string(files.sml)?.replace(path.as_ref(), DAT_TOKEN);
        sml.write_all(code.as_bytes())?;
        let mut blobs = BTreeMap::new();
        let mut sources = BTreeMap::new();
        let regular = [("sig", files.sig), ("sml", sml.path()), ("dat", files.dat)];
        let extra = files.extra.unwrap_or_default();
        let required = regular
            .into_iter()
            .chain(files.trace.is_file().then_some(("trace", files.trace)))
            .map(|(role, path)| (role.to_owned(), path))
            .chain(
                extra
                    .iter()
                    .map(|extra| (extra_role(extra.declaration), extra.path)),
            );
        for (role, path) in required {
            let digest = file_sha256(path)?;
            self.local.publish_blob(&digest, path)?;
            blobs.insert(role, digest.clone());
            sources.insert(digest, path);
        }
        let manifest = TheoryManifest {
            metadata: TheoryMetadata {
                parents: metadata.parents.clone(),
                mldeps: metadata.mldeps.clone(),
                proof_timeout: metadata.proof_timeout,
            },
            blobs,
        };
        let entry = CacheEntry::theory(key.to_owned(), manifest.render(key))?;
        self.local.publish_theory(&entry, subject, sources)
    }

    pub(crate) fn require_remote(&self, key: &str) -> Result<bool> {
        let Some(remote) = self.remote else {
            return Ok(false);
        };
        let available = || -> Result<bool> {
            let read = CacheRead {
                required: true,
                revalidate: false,
            };
            let Some(entry) = remote.get_action(key, read, |entry| {
                TheoryManifest::parse(&entry.manifest, key).is_ok()
            })?
            else {
                return Ok(false);
            };
            Ok(remote.has_blobs(&entry, read)?)
        };
        if available()? {
            return Ok(true);
        }
        let Some(text) = read_optional(&self.local.action(key).join("manifest"))? else {
            return Ok(false);
        };
        self.publish_remote(remote, key, text)?;
        available()
    }

    pub(crate) fn drop_stale_worker_input(&self, key: &str, revalidate: bool) -> Result<bool> {
        let Some(manifests) = self.worker_manifests(key, revalidate)? else {
            return Ok(false);
        };
        if manifests.local.blobs == manifests.remote.blobs {
            return Ok(false);
        }
        self.local.drop_if_unchanged(key, &manifests.local_text)?;
        Ok(true)
    }

    pub(crate) fn worker_input_matches_remote(&self, key: &str, dat: &str) -> Result<bool> {
        Ok(self.worker_manifests(key, true)?.is_some_and(|manifests| {
            manifests.local.blobs == manifests.remote.blobs
                && manifests
                    .local
                    .blobs
                    .get("dat")
                    .is_some_and(|hash| hash == dat)
        }))
    }

    fn worker_manifests(&self, key: &str, revalidate: bool) -> Result<Option<WorkerManifests>> {
        let Some(remote) = self.remote else {
            return Ok(None);
        };
        let Some(local_text) = read_optional(&self.local.action(key).join("manifest"))? else {
            return Ok(None);
        };
        let read = CacheRead {
            required: true,
            revalidate,
        };
        let Some(remote) = remote.get_action(key, read, |entry| {
            TheoryManifest::parse(&entry.manifest, key).is_ok()
        })?
        else {
            return Ok(None);
        };
        Ok(Some(WorkerManifests {
            local: TheoryManifest::parse(&local_text, key)?,
            remote: TheoryManifest::parse(&remote.manifest, key)?,
            local_text,
        }))
    }

    pub(crate) fn repair_worker_entry(
        &self,
        key: &str,
        accept: impl FnOnce(&TheoryManifest) -> bool,
        parents_match: impl Fn(&Path) -> Result<bool>,
    ) -> Result<bool> {
        let Some(remote) = self.remote else {
            return Ok(false);
        };
        let Some(text) = read_optional(&self.local.action(key).join("manifest"))? else {
            return Ok(false);
        };
        let Ok(parsed) = TheoryManifest::parse(&text, key) else {
            return Ok(false);
        };
        if !accept(&parsed)
            || !parsed.blobs.values().all(|digest| {
                file_sha256(&self.local.blob(digest)).is_ok_and(|hash| hash == *digest)
            })
            || !parents_match(&self.local.blob(&parsed.blobs["dat"]))?
        {
            return Ok(false);
        }
        let policy = CacheRead {
            revalidate: true,
            required: false,
        };
        let resident = remote.get_action(key, policy, |_| true)?;
        let compatible = |entry: &RemoteAction| {
            let theirs = TheoryManifest::parse(&entry.manifest, key)?;
            if !outputs_equal_except_dat(&parsed, &theirs) {
                return Ok(false);
            }
            let digest = &theirs.blobs["dat"];
            if digest == &parsed.blobs["dat"] {
                return Ok(true);
            }
            let stage = tempfile::tempdir_in(self.local.root)?;
            let dat = stage.path().join("resident.dat");
            Ok(remote.fetch_blob(digest, None, &dat)? && parents_match(&dat)?)
        };
        if let Some(entry) = &resident
            && !without_timeout(&text).eq(without_timeout(&entry.manifest))
            && !compatible(entry)?
        {
            return Ok(false);
        }
        let Some(record) = self.upload_entry_blobs(text, &parsed, |digest, size, path| {
            let present = resident
                .as_ref()
                .is_some_and(|entry| entry.blobs.iter().any(|blob| blob.digest() == digest))
                && remote.confirm_blob_payload(digest, size)?;
            Ok(present || remote.put_blob(digest, path)?)
        })?
        else {
            return Ok(false);
        };
        self.publish_remote_action(remote, key, &record, &parsed, resident, compatible)
    }

    fn publish_remote(&self, remote: &CacheClient, key: &str, local: String) -> Result<()> {
        self.publish_remote_with(remote, key, local, None)
    }

    fn publish_remote_with(
        &self,
        remote: &CacheClient,
        key: &str,
        local: String,
        replace: Option<ReplaceResident<'_>>,
    ) -> Result<()> {
        let manifest = TheoryManifest::parse(&local, key)?;
        let policy = CacheRead {
            revalidate: true,
            required: false,
        };
        let mut resident = remote.get_action(key, policy, |_| true)?;
        if replace.is_none() {
            needs_remote_action(key, &local, &manifest, resident.as_ref(), |_| Ok(false))?;
        }
        let Some(record) = self.upload_entry_blobs(local, &manifest, |digest, _, path| {
            Ok(remote.put_blob(digest, path)?)
        })?
        else {
            return Ok(());
        };
        let replace_for = |entry: &RemoteAction| -> Result<Option<&'static str>> {
            let Some(replace) = &replace else {
                return Ok(None);
            };
            if retired(key, &entry.manifest)
                || without_timeout(&record.manifest).eq(without_timeout(&entry.manifest))
            {
                return Ok(None);
            }
            if worker_entry_lost_payload(remote, entry)? {
                return Ok(Some("the cache no longer holds all of its blobs"));
            }
            if replace(entry)? {
                return Ok(Some("its recorded parents differ from the cache's"));
            }
            Ok(None)
        };
        let reason = resident.as_ref().map(&replace_for).transpose()?.flatten();
        if reason.is_none()
            && replace.is_some()
            && needs_remote_action(key, &record.manifest, &manifest, resident.as_ref(), |_| {
                Ok(false)
            })
            .is_err()
        {
            self.local.drop_if_unchanged(key, &record.manifest)?;
            bail!("the remote cache holds different outputs for the action");
        }
        if let Some(reason) = reason {
            eprintln!("holbuild: warning: replacing remote cache entry {key}: {reason}");
            self.repair_replicas(remote, key, &record, |entry| {
                replace_for(entry)
                    .map(|reason| reason.is_some())
                    .map_err(io::Error::other)
            });
            resident = remote.get_action(
                key,
                CacheRead {
                    required: true,
                    ..policy
                },
                |_| true,
            )?;
            if let Some(entry) = &resident
                && worker_entry_lost_payload(remote, entry)?
            {
                return Err(RemoteRepairFailed(key.to_owned()).into());
            }
        }
        if self.publish_remote_action(remote, key, &record, &manifest, resident, |_| Ok(false))?
            && self.trace
        {
            eprintln!("holbuild: remote cache published: {key}");
        }
        Ok(())
    }

    fn upload_entry_blobs(
        &self,
        text: String,
        manifest: &TheoryManifest,
        upload: impl Fn(&str, u64, &Path) -> Result<bool>,
    ) -> Result<Option<RemoteAction>> {
        let mut blobs = Vec::new();
        for digest in manifest.blobs.values().collect::<BTreeSet<_>>() {
            let path = self.local.blob(digest);
            let size = fs::metadata(&path)?.len();
            if !upload(digest, size, &path)? {
                return Ok(None);
            }
            blobs.push(CacheBlob::new(digest.clone(), size)?);
        }
        Ok(Some(RemoteAction {
            manifest: text,
            blobs,
        }))
    }

    fn publish_remote_action(
        &self,
        remote: &CacheClient,
        key: &str,
        record: &RemoteAction,
        manifest: &TheoryManifest,
        mut resident: Option<RemoteAction>,
        compatible: impl Fn(&RemoteAction) -> Result<bool>,
    ) -> Result<bool> {
        let repair = resident.is_some() && manifest.metadata.proof_timeout.is_some();
        let required = CacheRead {
            required: true,
            revalidate: true,
        };
        if resident
            .as_ref()
            .is_some_and(|entry| retired(key, &entry.manifest))
        {
            eprintln!(
                "holbuild: warning: replacing remote cache entry {key}: it uses a retired format"
            );
            self.repair_replicas(remote, key, record, |entry| {
                Ok(retired(key, &entry.manifest))
            });
            resident = remote.get_action(key, required, |_| true)?;
            if resident
                .as_ref()
                .is_some_and(|entry| retired(key, &entry.manifest))
            {
                bail!(
                    "could not replace remote cache entry {key}, which still uses a retired format"
                );
            }
        }
        for attempt in 0..=3 {
            if !needs_remote_action(
                key,
                &record.manifest,
                manifest,
                resident.as_ref(),
                &compatible,
            )? {
                if repair {
                    self.repair_replicas(remote, key, record, |entry| {
                        needs_remote_action(
                            key,
                            &record.manifest,
                            manifest,
                            Some(entry),
                            &compatible,
                        )
                        .map_err(io::Error::other)
                    });
                }
                return Ok(true);
            }
            if attempt == 3 {
                if resident.is_none() {
                    bail!("action missing after publication");
                }
                bail!("weaker proof-timeout observed after publication");
            }
            if !remote.put_action(key, record)? {
                return Ok(false);
            }
            resident = remote.get_action(key, required, |_| true)?;
        }
        Ok(false)
    }

    fn repair_replicas(
        &self,
        remote: &CacheClient,
        key: &str,
        record: &RemoteAction,
        should_replace: impl Fn(&RemoteAction) -> io::Result<bool>,
    ) {
        if let Some(error) = remote.repair_action_replicas(key, record, should_replace) {
            self.warn_restore(&error);
        }
    }
}

fn needs_remote_action(
    key: &str,
    local: &str,
    incoming: &TheoryManifest,
    resident: Option<&RemoteAction>,
    compatible: impl FnOnce(&RemoteAction) -> Result<bool>,
) -> Result<bool> {
    let Some(resident) = resident else {
        return Ok(true);
    };
    if retired(key, &resident.manifest) {
        return Ok(true);
    }
    let existing = TheoryManifest::parse(&resident.manifest, key)?;
    if !without_timeout(local).eq(without_timeout(&resident.manifest)) && !compatible(resident)? {
        bail!("resident manifest differs outside proof-timeout");
    }
    Ok(incoming.metadata.proof_timeout.unwrap_or(f64::INFINITY)
        < existing.metadata.proof_timeout.unwrap_or(f64::INFINITY))
}

fn worker_entry_lost_payload(remote: &CacheClient, entry: &RemoteAction) -> io::Result<bool> {
    for blob in &entry.blobs {
        if !remote.blob_payload_present(blob.digest(), blob.size(), true)? {
            return Ok(true);
        }
    }
    Ok(false)
}

#[derive(Debug)]
pub(crate) struct RemoteRepairFailed(String);

impl std::fmt::Display for RemoteRepairFailed {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            out,
            "could not replace remote cache entry {}, whose blobs the cache lost",
            self.0
        )
    }
}

impl std::error::Error for RemoteRepairFailed {}

fn outputs_equal_except_dat(left: &TheoryManifest, right: &TheoryManifest) -> bool {
    left.metadata.parents == right.metadata.parents
        && left.metadata.mldeps == right.metadata.mldeps
        && left
            .blobs
            .iter()
            .filter(|(role, _)| role.as_str() != "dat")
            .eq(right
                .blobs
                .iter()
                .filter(|(role, _)| role.as_str() != "dat"))
}

fn without_timeout(text: &str) -> impl Iterator<Item = &str> {
    text.split_inclusive('\n')
        .filter(|line| !line.starts_with("proof-timeout="))
}

impl TheoryPolicy {
    fn check(&self, manifest: &TheoryManifest) -> Result<()> {
        let built = manifest.metadata.proof_timeout;
        if !self.allow_timeout_discrepancy
            && self
                .timeout
                .is_some_and(|want| built.is_none_or(|built| built > want))
        {
            bail!(
                "cache entry built with insufficient tactic-timeout contract: built {}, requested {}",
                timeout_text(built),
                timeout_text(self.timeout)
            );
        }
        if self.require_trace && !manifest.blobs.contains_key("trace") {
            bail!("cache manifest missing blob role: trace");
        }
        Ok(())
    }
}

impl TheoryFiles<'_> {
    pub(crate) fn mirror(&self) -> io::Result<()> {
        for path in [self.dat, self.sig, self.sml, self.trace] {
            if path != self.trace || path.is_file() {
                copy_atomic(path, &crate::outputs::hol_objs_copy(path))?;
            }
        }
        Ok(())
    }

    fn check(&self, manifest: &TheoryManifest) -> Result<()> {
        let Some(extra) = self.extra else {
            return Ok(());
        };
        manifest.check_extra_outputs(extra.iter().map(|extra| extra.declaration))
    }

    fn install(
        &self,
        cache: &FileCache<'_>,
        manifest: &TheoryManifest,
        validate: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<()> {
        let mut sources = BTreeMap::new();
        for (role, digest) in &manifest.blobs {
            let source = cache.blob(digest);
            let found = match file_sha256(&source) {
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    return Err(error)
                        .context(InvalidLocalBlob(format!("cache blob missing: {digest}")));
                }
                result => result?,
            };
            if found != *digest {
                return Err(InvalidLocalBlob(format!(
                    "cache blob missing or corrupt: {digest} (local blob SHA256 mismatch)"
                ))
                .into());
            }
            touch(&source).ok();
            sources.insert(role.as_str(), source);
        }
        validate(&sources["dat"]).context(ParentMismatch)?;
        let path = self.dat.to_string_lossy();
        let code = fs::read_to_string(&sources["sml"])?.replace(DAT_TOKEN, path.as_ref());
        copy_atomic(&sources["dat"], self.dat)?;
        copy_atomic(&sources["sig"], self.sig)?;
        write_atomic(self.sml, &code)?;
        if let Some(trace) = sources.get("trace") {
            copy_atomic(trace, self.trace)?;
        }
        self.mirror()?;
        for extra in self.extra.unwrap_or_default() {
            let role = extra_role(extra.declaration);
            let digest = &manifest.blobs[&role];
            if !extra
                .path
                .symlink_metadata()
                .is_ok_and(|metadata| metadata.is_file())
                || !file_sha256(extra.path).is_ok_and(|found| found == *digest)
            {
                copy_atomic(&sources[role.as_str()], extra.path)?;
            }
        }
        Ok(())
    }
}

#[derive(Debug)]
struct ParentMismatch;

impl std::fmt::Display for ParentMismatch {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("parent outputs differ")
    }
}

#[derive(Debug)]
struct InvalidLocalBlob(String);

impl std::fmt::Display for InvalidLocalBlob {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for InvalidLocalBlob {}

#[derive(Debug)]
pub(crate) struct MissingCacheBlob(String);

impl std::fmt::Display for MissingCacheBlob {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "source cache blob missing: {}", self.0)
    }
}

impl std::error::Error for MissingCacheBlob {}

fn cpu_pressure() -> Option<u64> {
    fs::read_to_string("/proc/pressure/cpu")
        .ok()?
        .lines()
        .next()?
        .split_whitespace()
        .find_map(|field| field.strip_prefix("total="))?
        .parse()
        .ok()
}

fn checked_entry(
    key: &str,
    text: String,
    accept: impl Fn(&TheoryManifest) -> Result<()>,
) -> Result<CacheEntry> {
    accept(&TheoryManifest::parse(&text, key)?)?;
    CacheEntry::theory(key.to_owned(), text)
}

fn disk_full(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause
            .downcast_ref::<io::Error>()
            .is_some_and(|error| error.kind() == io::ErrorKind::StorageFull)
    })
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::Path;

    use holbuild_core::sha256_hex;

    use super::{TheoryCache, TheoryFiles, TheoryMetadata, TheoryPolicy};

    #[test]
    fn large_initializer_restores_with_relocated_data_path() {
        let scratch = tempfile::tempdir().unwrap();
        let cache_dir = scratch.path().join("cache");
        let cache = TheoryCache::new(&cache_dir, None);
        let key = sha256_hex("large theory");
        let original = tempfile::tempdir_in(scratch.path()).unwrap();
        let relocated = scratch.path().join("restored");
        let padding = "x".repeat(8_000_000);
        let initializer = |path: &Path| {
            let path = path.display();
            format!("{path}{path}{padding}{path}")
        };
        let signature = original.path().join("LargeTheory.sig");
        let source = original.path().join("LargeTheory.sml");
        let data = original.path().join("LargeTheory.dat");
        fs::write(&signature, "signature").unwrap();
        fs::write(&source, initializer(&data)).unwrap();
        fs::write(&data, "data").unwrap();
        cache
            .publish(
                &key,
                "LargeTheory",
                &TheoryFiles {
                    sig: &signature,
                    sml: &source,
                    dat: &data,
                    trace: &original.path().join("trace"),
                    extra: Some(&[]),
                },
                &TheoryMetadata {
                    parents: Vec::new(),
                    mldeps: Vec::new(),
                    proof_timeout: None,
                },
            )
            .unwrap();
        drop(original);
        let destination = relocated.join("LargeTheory.dat");
        let restored = TheoryFiles {
            sig: &relocated.join("LargeTheory.sig"),
            sml: &relocated.join("LargeTheory.sml"),
            dat: &destination,
            trace: &relocated.join("trace"),
            extra: Some(&[]),
        };
        let policy = TheoryPolicy {
            timeout: None,
            allow_timeout_discrepancy: false,
            require_trace: false,
            required: false,
        };
        assert!(
            cache
                .restore(&key, "LargeTheory", &policy, &restored, |_| Ok(()))
                .unwrap()
                .is_some()
        );
        assert_eq!(
            fs::read_to_string(restored.sml).unwrap(),
            initializer(&destination)
        );
    }
}

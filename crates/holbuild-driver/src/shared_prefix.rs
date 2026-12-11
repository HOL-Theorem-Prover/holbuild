use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::{fs, io};

use anyhow::{Context, Result, bail};
use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction, file_sha256, sha256_hex};

use crate::files::{copy_atomic, remove_if_present};
use crate::kv;
use crate::local_heap::{StateFamily, same_path};
use crate::proof_script::{CheckpointKind, ProofScript, SharedCandidate};
use crate::saved_state::resume_parent;
use crate::shared_restore::{RestorePhases, Step};

const PREFIX: &str = "holbuild-shared-failed-prefix-v1";
const CHECKPOINT: &str = "holbuild-shared-checkpoint-v1";
const INDEX: &str = "holbuild-shared-checkpoint-index-v1";
const SIDECARS: [&str; 3] = ["ok", "meta", "prefix"];
const READ: CacheRead = CacheRead {
    required: true,
    revalidate: true,
};

pub(crate) struct SharedPrefix<'a> {
    remote: &'a CacheClient,
    phases: &'a RestorePhases,
    store: &'a Path,
    root: PathBuf,
    key: String,
    heap: String,
    index: String,
    resident: Option<Resident>,
    pending: Mutex<Option<PrefixUpload>>,
    restored: Mutex<Option<StateFamily>>,
}

#[derive(Clone)]
pub(crate) struct Resident {
    pub(crate) path: PathBuf,
    pub(crate) blob: CacheBlob,
    pub(crate) _family: Option<Arc<StateFamily>>,
}

pub(crate) struct PrefixUpload {
    target: Option<UploadHeap>,
    entries: Vec<PendingEntry>,
    snapshot: Snapshot,
}

struct UploadHeap {
    key: String,
    index: String,
    blob: CacheBlob,
}

struct PendingEntry {
    key: String,
    record: RemoteAction,
}

struct Snapshot {
    root: tempfile::TempDir,
    files: BTreeMap<PathBuf, PendingBlob>,
}

struct PendingBlob {
    path: PathBuf,
    blob: CacheBlob,
}

impl<'a> SharedPrefix<'a> {
    pub(crate) fn new(
        remote: &'a CacheClient,
        store: &'a Path,
        root: PathBuf,
        heap: &str,
        package: &str,
        relative_path: &str,
        phases: &'a RestorePhases,
    ) -> Self {
        let key = sha256_hex(format!(
            "{PREFIX}\nheap={heap}\npackage={package}\npath={relative_path}\n"
        ));
        Self {
            remote,
            phases,
            store,
            root,
            key,
            heap: heap.to_owned(),
            index: sha256_hex(format!(
                "{INDEX}\nheap={heap}\npackage={package}\npath={relative_path}\n"
            )),
            resident: None,
            pending: Mutex::default(),
            restored: Mutex::default(),
        }
    }

    pub(crate) fn on_heap(mut self, resident: Resident) -> Self {
        self.resident = Some(resident);
        self
    }

    pub(crate) fn restore(&self, script: &ProofScript<'_>, base_state: &Path) -> Result<()> {
        let candidates = script.shared_candidates();
        let spine_paths = candidates
            .iter()
            .map(|candidate| candidate.checkpoint.path.as_path())
            .collect();
        if let Some(resident) = &self.resident {
            for (key, candidate) in self.listed(&candidates)? {
                let binding = Binding::on_heap(&key, candidate, &spine_paths, resident);
                match self.restore_candidate(&binding) {
                    Ok(true) => break,
                    Ok(false) => (),
                    Err(error) => {
                        eprintln!(
                            "holbuild: warning: could not restore shared checkpoint: {error:#}"
                        );
                        println!(
                            "holbuild resume: rejected shared {} checkpoint {key}",
                            candidate.kind.tag()
                        );
                    }
                }
            }
        } else if let Some(record) = self.phases.measure(Step::Probe, || {
            self.remote.get_action(&self.key, READ, |_| true)
        })? {
            let checkpoint_key = kv::find(&record.manifest, "key");
            if let Some(candidate) = candidates.iter().find(|candidate| {
                candidate.kind == CheckpointKind::FailedPrefix
                    && checkpoint_key == Some(candidate.key().as_str())
            }) {
                let binding = Binding {
                    key: &self.key,
                    candidate,
                    base: base_state,
                    resident: None,
                    spines: &spine_paths,
                };
                self.place(&binding, &record)?;
            }
        }
        Ok(())
    }

    fn listed<'s>(
        &self,
        candidates: &'s [SharedCandidate<'s>],
    ) -> Result<Vec<(String, &'s SharedCandidate<'s>)>> {
        let mut keys: Vec<_> = candidates
            .iter()
            .map(|candidate| (self.candidate_key(candidate), candidate))
            .collect();
        let count = keys.len();
        if count == 0 {
            return Ok(keys);
        }
        let index = self.phases.measure(Step::Probe, || {
            self.remote.get_action(&self.index, READ, |record| {
                record.manifest.lines().next() == Some(INDEX)
            })
        })?;
        self.phases.index(index.is_some());
        if let Some(index) = &index {
            let published: BTreeSet<_> = index
                .manifest
                .lines()
                .filter_map(|line| line.strip_prefix("checkpoint="))
                .collect();
            keys.retain(|(key, _)| published.contains(key.as_str()));
            println!(
                "shared checkpoint index lists {} of {count} candidates",
                keys.len()
            );
        } else {
            println!("no shared checkpoint index: probing all {count} candidates");
        }
        Ok(keys)
    }

    fn candidate_key(&self, candidate: &SharedCandidate<'_>) -> String {
        sha256_hex(format!(
            "{CHECKPOINT}\nheap={}\nkind={}\ncheckpoint-key={}\n",
            self.heap,
            candidate.kind.tag(),
            candidate.key()
        ))
    }

    fn restore_candidate(&self, binding: &Binding<'_>) -> Result<bool> {
        let Some(record) = self.phases.measure(Step::Probe, || {
            self.remote.get_action(binding.key, READ, |_| true)
        })?
        else {
            return Ok(false);
        };
        self.place(binding, &record)
    }

    fn place(&self, binding: &Binding<'_>, record: &RemoteAction) -> Result<bool> {
        let checkpoint = binding.candidate.checkpoint;
        let Some(files) = self.select(record, binding)? else {
            return Ok(false);
        };
        let family_key = binding.resident.map_or_else(
            || {
                files
                    .iter()
                    .find(|file| file.state)
                    .expect("shared manifest has a leaf")
                    .blob
                    .digest()
            },
            |resident| resident.blob.digest(),
        );
        let family = StateFamily::open(self.store, family_key)?;
        let marker = checkpoint.path.with_added_extension("ok");
        let marker_file = files
            .iter()
            .find(|file| file.path == marker)
            .context("shared checkpoint has no marker")?;
        let marker_stage = family.blob(marker_file.blob.digest());
        self.fetch(binding.key, marker_file.blob, &marker_stage)?;
        if !checkpoint.accepts_marker(&fs::read_to_string(&marker_stage)?) {
            return Ok(false);
        }
        let mut prior = binding.base;
        for file in files.iter().filter(|file| file.path != marker) {
            let at = family.blob(file.blob.digest());
            self.fetch(binding.key, file.blob, &at)?;
            if file.state {
                if self.phases.measure(Step::ModuleCheck, || {
                    crate::saved_state::has_external_modules(&at)
                })? || !resume_parent(&at)?.is_some_and(|parent| same_path(&parent, prior))
                {
                    bail!(
                        "shared checkpoint failed validation: {}",
                        checkpoint.path.display()
                    );
                }
                prior = &file.path;
            }
        }
        self.phases.measure(Step::Place, || {
            remove_if_present(&marker)?;
            for file in files.iter().filter(|file| file.path != marker) {
                let source = family.blob(file.blob.digest());
                if file.state {
                    family.place(file.blob.digest(), &file.path)?;
                } else {
                    self.copy_sidecar(&source, file)?;
                }
            }
            self.copy_sidecar(&marker_stage, marker_file)
        })?;
        if !binding.candidate.usable() {
            crate::proof_checkpoints::remove_checkpoint(&checkpoint.path)?;
            bail!(
                "shared checkpoint failed validation: {}",
                checkpoint.path.display()
            );
        }
        *self.restored.lock().expect("restored family") = Some(family);
        let kind = binding.candidate.kind.tag();
        let standalone = if binding.resident.is_some() {
            ""
        } else {
            "standalone "
        };
        println!(
            "restored shared {standalone}{kind} checkpoint {}",
            checkpoint.path.strip_prefix(&self.root)?.display()
        );
        println!(
            "holbuild resume: selected shared {kind} checkpoint {}",
            binding.key
        );
        Ok(true)
    }

    fn fetch(&self, key: &str, blob: &CacheBlob, destination: &Path) -> Result<()> {
        if file_sha256(destination).is_ok_and(|hash| hash == blob.digest()) {
            self.phases.store_hit();
            return Ok(());
        }
        let fetched = self.phases.measure(Step::Fetch, || {
            self.remote
                .fetch_blob(blob.digest(), Some(blob.size()), destination)
        })?;
        if !fetched {
            bail!(
                "the cache lost blob {} of shared entry {key}",
                blob.digest()
            );
        }
        self.phases.downloaded(blob.size(), false);
        Ok(())
    }

    fn copy_sidecar(&self, source: &Path, file: &EntryFile<'_>) -> io::Result<()> {
        copy_atomic(source, &file.path)?;
        self.phases.copied(file.blob.size());
        Ok(())
    }

    fn select<'b>(
        &self,
        record: &'b RemoteAction,
        binding: &Binding<'_>,
    ) -> Result<Option<Vec<EntryFile<'b>>>> {
        let mut lines = record.manifest.lines();
        let header = if binding.resident.is_some() {
            CHECKPOINT
        } else {
            PREFIX
        };
        if lines.next() != Some(header)
            || lines.next().and_then(|line| line.strip_prefix("kind="))
                != Some(binding.candidate.kind.tag())
        {
            return Ok(None);
        }
        if let Some(resident) = binding.resident {
            let heap = lines
                .next()
                .and_then(|line| line.strip_prefix("blob="))
                .and_then(|line| line.strip_suffix(" heap"));
            if heap != Some(resident.blob.digest()) {
                return Ok(None);
            }
        }
        let mut files = Vec::new();
        let mut leaf = false;
        let mut states = BTreeSet::new();
        let mut paths = BTreeSet::new();
        for line in lines.filter_map(|line| line.strip_prefix("blob=")) {
            let mut fields = line.splitn(3, ' ');
            let hash = fields.next().context("shared checkpoint has no digest")?;
            let role = fields.next().context("shared checkpoint has no role")?;
            let name = fields.next().context("shared checkpoint has no path")?;
            let blob = record
                .blobs
                .iter()
                .find(|blob| blob.digest() == hash)
                .context("shared checkpoint references an unlisted blob")?;
            let path = self.destination(binding, role, name)?;
            if !paths.insert(path.clone()) {
                bail!("duplicate shared checkpoint path: {name}");
            }
            let state = match role {
                "leaf" => {
                    leaf = true;
                    true
                }
                "spine" => {
                    if leaf {
                        bail!("shared checkpoint spine follows the leaf");
                    }
                    states.insert(path.clone());
                    true
                }
                "spine-sidecar" => {
                    if !states.contains(&path.with_extension("")) {
                        bail!("unexpected shared checkpoint sidecar: {name}");
                    }
                    false
                }
                _ => false,
            };
            files.push(EntryFile { path, blob, state });
        }
        if !leaf {
            bail!("shared checkpoint manifest needs one leaf");
        }
        Ok(Some(files))
    }

    fn destination(&self, binding: &Binding<'_>, role: &str, name: &str) -> Result<PathBuf> {
        let checkpoint = binding.candidate.checkpoint;
        if role == "sidecar" {
            if let Some(suffix) = name
                .strip_prefix('.')
                .filter(|suffix| binding.candidate.kind.sidecars().contains(suffix))
            {
                return Ok(checkpoint.path.with_added_extension(suffix));
            }
            bail!("unexpected shared checkpoint sidecar: {name}");
        }
        let relative = Path::new(name);
        if name.is_empty()
            || !relative
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
        {
            bail!("shared checkpoint path leaves the checkpoint tree: {name}");
        }
        let path = self.root.join(relative);
        let valid_spine = |path: &Path| binding.spines.contains(path);
        let accepted = match role {
            "leaf" => path == checkpoint.path,
            "spine" => valid_spine(&path),
            "spine-sidecar" => {
                valid_spine(&path.with_extension(""))
                    && SIDECARS.iter().any(|suffix| {
                        path.extension()
                            .is_some_and(|extension| extension == *suffix)
                    })
            }
            _ => false,
        };
        if !accepted {
            bail!("unexpected shared checkpoint {role} path: {name}");
        }
        Ok(path)
    }

    pub(crate) fn capture(
        &self,
        script: &ProofScript<'_>,
        base_state: &Path,
        expected: Option<&Resident>,
    ) {
        let resident = expected.or(self.resident.as_ref());
        match self.prepare(script, base_state, resident) {
            Ok(prefix) => *self.pending.lock().expect("shared checkpoint publication") = prefix,
            Err(error) => {
                eprintln!("holbuild: warning: could not stage shared checkpoints: {error:#}");
            }
        }
    }

    pub(crate) fn publication(&self) -> Option<PrefixUpload> {
        self.pending
            .lock()
            .expect("shared checkpoint publication")
            .take()
    }

    fn prepare(
        &self,
        script: &ProofScript<'_>,
        base_state: &Path,
        resident: Option<&Resident>,
    ) -> Result<Option<PrefixUpload>> {
        if let Some(resident) = resident
            && file_sha256(&resident.path)? != resident.blob.digest()
        {
            bail!("the deps-loaded heap no longer matches the state saved by the preload");
        }
        let candidates = script.shared_candidates();
        let mut candidates: Vec<_> = candidates
            .into_iter()
            .filter(SharedCandidate::usable)
            .collect();
        let anchor = resident.map_or(base_state, |heap| heap.path.as_path());
        let target = resident.map(|resident| UploadHeap {
            key: self.heap.clone(),
            index: self.index.clone(),
            blob: resident.blob.clone(),
        });
        if target.is_none() {
            candidates.retain(|candidate| candidate.kind == CheckpointKind::FailedPrefix);
            candidates.truncate(1);
        }
        if candidates.is_empty() {
            return Ok(None);
        }
        let mut snapshot = Snapshot {
            root: tempfile::tempdir_in(&self.root)?,
            files: BTreeMap::new(),
        };
        let mut entries = Vec::new();
        for candidate in candidates {
            let chain = match Self::chain(&candidate.checkpoint.path, anchor, &self.root) {
                Ok(chain) => chain,
                Err(error) => {
                    eprintln!(
                        "holbuild: warning: could not stage shared checkpoint {}: {error:#}",
                        candidate.checkpoint.path.display()
                    );
                    continue;
                }
            };
            if let Some(entry) = self.stage(&mut snapshot, &candidate, target.as_ref(), &chain)? {
                entries.push(entry);
            }
        }
        Ok((!entries.is_empty()).then_some(PrefixUpload {
            target,
            entries,
            snapshot,
        }))
    }

    fn stage(
        &self,
        snapshot: &mut Snapshot,
        candidate: &SharedCandidate<'_>,
        target: Option<&UploadHeap>,
        chain: &[PathBuf],
    ) -> Result<Option<PendingEntry>> {
        let (key, mut record) = if let Some(target) = target {
            let key = self.candidate_key(candidate);
            let manifest = format!(
                "{CHECKPOINT}\nkind={}\nblob={} heap\n",
                candidate.kind.tag(),
                target.blob.digest()
            );
            (
                key,
                RemoteAction {
                    manifest,
                    blobs: vec![target.blob.clone()],
                },
            )
        } else {
            (
                self.key.clone(),
                RemoteAction {
                    manifest: format!("{PREFIX}\nkind=failed_prefix\n"),
                    blobs: Vec::new(),
                },
            )
        };
        let Some((leaf, spine)) = chain.split_last() else {
            return Ok(None);
        };
        for path in spine {
            snapshot.add(
                &mut record,
                path,
                "spine",
                &path.strip_prefix(&self.root)?.to_string_lossy(),
            )?;
        }
        for path in spine {
            for suffix in SIDECARS {
                let sidecar = path.with_added_extension(suffix);
                if sidecar.is_file() {
                    snapshot.add(
                        &mut record,
                        &sidecar,
                        "spine-sidecar",
                        &sidecar.strip_prefix(&self.root)?.to_string_lossy(),
                    )?;
                }
            }
        }
        snapshot.add(
            &mut record,
            leaf,
            "leaf",
            &leaf.strip_prefix(&self.root)?.to_string_lossy(),
        )?;
        for suffix in candidate.kind.sidecars() {
            let sidecar = leaf.with_added_extension(suffix);
            if sidecar.is_file() {
                snapshot.add(&mut record, &sidecar, "sidecar", &format!(".{suffix}"))?;
            }
        }
        if target.is_none() {
            writeln!(record.manifest, "key={}", candidate.key())?;
        }
        Ok(Some(PendingEntry { key, record }))
    }

    fn chain(leaf: &Path, base: &Path, root: &Path) -> Result<Vec<PathBuf>> {
        let mut reversed = Vec::new();
        let mut visited = BTreeSet::new();
        let mut path = leaf.to_owned();
        while !same_path(&path, base) {
            if !path.starts_with(root) || !visited.insert(path.clone()) {
                bail!("shared checkpoint chain leaves its checkpoint tree");
            }
            let parent = resume_parent(&path)?.context("shared checkpoint has no parent")?;
            reversed.push(path);
            path = parent;
        }
        reversed.reverse();
        Ok(reversed)
    }
}

struct Binding<'a> {
    key: &'a str,
    candidate: &'a SharedCandidate<'a>,
    base: &'a Path,
    resident: Option<&'a Resident>,
    spines: &'a BTreeSet<&'a Path>,
}

impl<'a> Binding<'a> {
    fn on_heap(
        key: &'a str,
        candidate: &'a SharedCandidate<'a>,
        spines: &'a BTreeSet<&'a Path>,
        resident: &'a Resident,
    ) -> Self {
        Self {
            key,
            candidate,
            base: &resident.path,
            resident: Some(resident),
            spines,
        }
    }
}

struct EntryFile<'a> {
    path: PathBuf,
    blob: &'a CacheBlob,
    state: bool,
}

impl PrefixUpload {
    pub(crate) fn publish(self, remote: &CacheClient, reads: &mut u64) -> Result<u64> {
        if let Some(target) = &self.target
            && !target.current(remote, reads)?
        {
            println!("the shared deps-loaded heap was replaced: not publishing its checkpoints");
            return Ok(0);
        }
        let mut sent = BTreeSet::new();
        for file in self.snapshot.files.values() {
            if !sent.contains(file.blob.digest())
                && remote.put_blob(file.blob.digest(), &file.path)?
            {
                sent.insert(file.blob.digest());
            }
        }
        if let Some(target) = &self.target
            && !target.current(remote, reads)?
        {
            println!("the shared deps-loaded heap was replaced: not publishing its checkpoints");
            return Ok(0);
        }
        if let Some(target) = &self.target {
            sent.insert(target.blob.digest());
        }
        let mut used = Vec::new();
        for entry in self.entries {
            if entry
                .record
                .blobs
                .iter()
                .all(|blob| sent.contains(blob.digest()))
                && remote.put_action(&entry.key, &entry.record)?
            {
                used.push(entry.key);
            }
        }
        if let Some(target) = &self.target {
            target.update_index(remote, &used, reads)?;
        }
        Ok(u64::try_from(used.len())?)
    }
}

impl UploadHeap {
    fn current(&self, remote: &CacheClient, reads: &mut u64) -> Result<bool> {
        let line = format!("blob={} heap", self.blob.digest());
        *reads += 1;
        Ok(remote
            .get_action(&self.key, READ, |record| {
                record.manifest.lines().any(|entry| entry == line)
            })?
            .is_some())
    }

    fn update_index(&self, remote: &CacheClient, used: &[String], reads: &mut u64) -> Result<()> {
        if used.is_empty() {
            return Ok(());
        }
        *reads += 1;
        let prior = remote.get_action(&self.index, READ, |record| {
            record.manifest.lines().next() == Some(INDEX)
        })?;
        let mut seen = BTreeSet::new();
        let entries = used
            .iter()
            .map(String::as_str)
            .chain(prior.iter().flat_map(|record| {
                record
                    .manifest
                    .lines()
                    .filter_map(|line| line.strip_prefix("checkpoint="))
            }));
        let added = entries
            .filter(|&key| seen.insert(key))
            .take(1024)
            .map(|key| format!("checkpoint={key}"));
        let lines: Vec<_> = std::iter::once(INDEX.to_owned()).chain(added).collect();
        let record = RemoteAction {
            manifest: kv::render(&lines),
            blobs: Vec::new(),
        };
        remote.put_action(&self.index, &record)?;
        Ok(())
    }
}

impl Snapshot {
    fn add(
        &mut self,
        record: &mut RemoteAction,
        source: &Path,
        role: &str,
        name: &str,
    ) -> Result<()> {
        let destination = self.root.path().join(self.files.len().to_string());
        let file = match self.files.entry(source.to_owned()) {
            std::collections::btree_map::Entry::Occupied(entry) => entry.into_mut(),
            std::collections::btree_map::Entry::Vacant(entry) => {
                let size = fs::copy(source, &destination)?;
                let blob = CacheBlob::new(file_sha256(&destination)?, size)?;
                entry.insert(PendingBlob {
                    path: destination,
                    blob,
                })
            }
        };
        writeln!(record.manifest, "blob={} {role} {name}", file.blob.digest())?;
        if !record.blobs.contains(&file.blob) {
            record.blobs.push(file.blob.clone());
        }
        Ok(())
    }
}

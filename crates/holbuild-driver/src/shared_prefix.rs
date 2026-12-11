use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result, bail};
use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction, file_sha256, sha256_hex};

use crate::files::copy_atomic;
use crate::kv;
use crate::local_heap::{place_heap, same_path};
use crate::proof_checkpoints::Checkpoint;
use crate::proof_script::ProofScript;
use crate::saved_state::resume_parent;

const PREFIX: &str = "holbuild-shared-failed-prefix-v1";
const SIDECARS: [&str; 3] = ["ok", "meta", "prefix"];
const READ: CacheRead = CacheRead {
    required: true,
    revalidate: true,
};

pub(crate) struct SharedPrefix<'a> {
    remote: &'a CacheClient,
    root: PathBuf,
    key: String,
    pending: Mutex<Option<PrefixUpload>>,
}

pub(crate) struct PrefixUpload {
    key: String,
    manifest: String,
    files: Vec<PendingBlob>,
    _snapshot: tempfile::TempDir,
}

struct PendingBlob {
    path: PathBuf,
    blob: CacheBlob,
}

impl<'a> SharedPrefix<'a> {
    pub(crate) fn new(
        remote: &'a CacheClient,
        root: PathBuf,
        heap: &str,
        package: &str,
        relative_path: &str,
    ) -> Self {
        let key = sha256_hex(format!(
            "{PREFIX}\nheap={heap}\npackage={package}\npath={relative_path}\n"
        ));
        Self {
            remote,
            root,
            key,
            pending: Mutex::default(),
        }
    }

    pub(crate) fn restore(&self, script: &ProofScript<'_>, base_state: &Path) -> Result<()> {
        let Some(record) = self.remote.get_action(&self.key, READ, |_| true)? else {
            return Ok(());
        };
        let Some((checkpoint, files)) = self.select(&record, script)? else {
            return Ok(());
        };
        fs::create_dir_all(&self.root)?;
        let snapshot = tempfile::tempdir_in(&self.root)?;
        let mut staged = BTreeMap::new();
        for (index, file) in files.iter().enumerate() {
            let at = snapshot.path().join(index.to_string());
            if !self
                .remote
                .fetch_blob(file.blob.digest(), Some(file.blob.size()), &at)?
            {
                bail!(
                    "the cache lost blob {} of shared entry {}",
                    file.blob.digest(),
                    self.key
                );
            }
            staged.insert(file.path.clone(), at);
        }
        let mut prior = base_state;
        for file in files.iter().filter(|file| file.state) {
            let state = &staged[&file.path];
            if crate::saved_state::has_external_modules(state)?
                || !resume_parent(state)?.is_some_and(|parent| same_path(&parent, prior))
            {
                bail!(
                    "shared checkpoint failed validation: {}",
                    checkpoint.path.display()
                );
            }
            prior = &file.path;
        }
        let marker = checkpoint.path.with_added_extension("ok");
        let text = fs::read_to_string(
            staged
                .get(&marker)
                .context("shared checkpoint has no marker")?,
        )?;
        if !checkpoint.accepts_marker(&text) {
            return Ok(());
        }
        for file in files {
            if file.path == marker {
                continue;
            }
            if file.state {
                place_heap(&staged[&file.path], &file.path)?;
            } else {
                copy_atomic(&staged[&file.path], &file.path)?;
            }
        }
        copy_atomic(&staged[&marker], &marker)?;
        if checkpoint.failed_steps().is_none() {
            crate::proof_checkpoints::remove_checkpoint(&checkpoint.path)?;
            bail!(
                "shared checkpoint failed validation: {}",
                checkpoint.path.display()
            );
        }
        println!(
            "restored shared standalone failed_prefix checkpoint {}",
            checkpoint.path.strip_prefix(&self.root)?.display(),
        );
        println!(
            "holbuild resume: selected shared failed_prefix checkpoint {}",
            self.key
        );
        Ok(())
    }

    fn select<'b>(
        &self,
        record: &'b RemoteAction,
        script: &'b ProofScript<'_>,
    ) -> Result<Option<(&'b Checkpoint, Vec<EntryFile<'b>>)>> {
        let mut lines = record.manifest.lines();
        if lines.next() != Some(PREFIX) || lines.next() != Some("kind=failed_prefix") {
            return Ok(None);
        }
        let Some(key) = kv::find(&record.manifest, "key") else {
            return Ok(None);
        };
        let Some(checkpoint) = script
            .failed_candidates()
            .find(|candidate| candidate.shared_key() == key)
        else {
            return Ok(None);
        };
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
            let path = self.destination(checkpoint, role, name)?;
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
        Ok(Some((checkpoint, files)))
    }

    fn destination(&self, checkpoint: &Checkpoint, role: &str, name: &str) -> Result<PathBuf> {
        if role == "sidecar" {
            if let Some(suffix) = name
                .strip_prefix('.')
                .filter(|suffix| SIDECARS.contains(suffix))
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
        let same_family = path.parent() == checkpoint.path.parent();
        let accepted = match role {
            "leaf" => path == checkpoint.path,
            "spine" => same_family && path.extension().is_some_and(|ext| ext == "save"),
            "spine-sidecar" => {
                same_family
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

    pub(crate) fn capture(&self, script: &ProofScript<'_>, base_state: &Path) {
        match self.prepare(script, base_state) {
            Ok(prefix) => *self.pending.lock().expect("shared prefix publication") = prefix,
            Err(error) => {
                eprintln!("holbuild: warning: could not stage the shared failed prefix: {error:#}");
            }
        }
    }

    pub(crate) fn publication(&self) -> Option<PrefixUpload> {
        self.pending
            .lock()
            .expect("shared prefix publication")
            .take()
    }

    fn prepare(&self, script: &ProofScript<'_>, base_state: &Path) -> Result<Option<PrefixUpload>> {
        let Some(replay) = script.failed_replays().pop() else {
            return Ok(None);
        };
        let leaf = replay.path();
        let checkpoint = script
            .failed_candidates()
            .find(|checkpoint| checkpoint.path == leaf)
            .context("the failed checkpoint disappeared from its proof plan")?;
        let chain = Self::chain(leaf, base_state)?;
        let snapshot = tempfile::tempdir_in(&self.root)?;
        let mut manifest = format!("{PREFIX}\nkind=failed_prefix\n");
        let mut files = Vec::new();
        for path in chain {
            let is_leaf = path == leaf;
            let role = if is_leaf { "leaf" } else { "spine" };
            let relative = path.strip_prefix(&self.root)?.to_string_lossy();
            add_blob(
                &mut files,
                &mut manifest,
                snapshot.path(),
                &path,
                role,
                &relative,
            )?;
            for suffix in SIDECARS {
                let sidecar = path.with_added_extension(suffix);
                if is_leaf || sidecar.is_file() {
                    let relative = sidecar.strip_prefix(&self.root)?.to_string_lossy();
                    let leaf_suffix = format!(".{suffix}");
                    let (role, name) = if is_leaf {
                        ("sidecar", leaf_suffix.as_str())
                    } else {
                        ("spine-sidecar", relative.as_ref())
                    };
                    add_blob(
                        &mut files,
                        &mut manifest,
                        snapshot.path(),
                        &sidecar,
                        role,
                        name,
                    )?;
                }
            }
        }
        writeln!(manifest, "key={}", checkpoint.shared_key())?;
        Ok(Some(PrefixUpload {
            key: self.key.clone(),
            manifest,
            files,
            _snapshot: snapshot,
        }))
    }

    fn chain(leaf: &Path, base: &Path) -> Result<Vec<PathBuf>> {
        let mut reversed = Vec::new();
        let mut visited = BTreeSet::new();
        let mut path = leaf.to_owned();
        while !same_path(&path, base) {
            if path.parent() != leaf.parent() || !visited.insert(path.clone()) {
                bail!("shared failed prefix leaves its checkpoint family");
            }
            let parent = resume_parent(&path)?.context("shared checkpoint has no parent")?;
            reversed.push(path);
            path = parent;
        }
        reversed.reverse();
        Ok(reversed)
    }
}

struct EntryFile<'a> {
    path: PathBuf,
    blob: &'a CacheBlob,
    state: bool,
}

impl PrefixUpload {
    pub(crate) fn publish(self, remote: &CacheClient) -> Result<bool> {
        let mut uploaded = BTreeSet::new();
        let mut blobs = Vec::new();
        for file in self.files {
            if uploaded.insert(file.blob.digest().to_owned()) {
                if !remote.put_blob(file.blob.digest(), &file.path)? {
                    return Ok(false);
                }
                blobs.push(file.blob);
            }
        }
        Ok(remote.put_action(
            &self.key,
            &RemoteAction {
                manifest: self.manifest,
                blobs,
            },
        )?)
    }
}

fn add_blob(
    files: &mut Vec<PendingBlob>,
    manifest: &mut String,
    snapshot: &Path,
    source: &Path,
    role: &str,
    name: &str,
) -> Result<()> {
    let path = snapshot.join(files.len().to_string());
    let size = fs::copy(source, &path)?;
    let blob = CacheBlob::new(file_sha256(&path)?, size)?;
    writeln!(manifest, "blob={} {role} {name}", blob.digest())?;
    files.push(PendingBlob { path, blob });
    Ok(())
}

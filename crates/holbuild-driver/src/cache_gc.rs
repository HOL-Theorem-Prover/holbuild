mod checkpoints;
mod worker;

pub(crate) use checkpoints::Budget;
pub(crate) use worker::WorkerCap;

pub(crate) use checkpoints::remove_checkpoint_family;

use std::collections::BTreeSet;
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, IsTerminal};
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result, bail};
use holbuild_core::RecordLock;

use crate::archive_cli::GcScope;
use crate::cache_config::GcConfig;
use crate::files::{children, read_optional, remove_obsolete_lock_dir, write_atomic};
use crate::fs_cache::{FileCache, blob_refs, touch};
use crate::lock::ProjectLock;
use crate::project::Project;
use crate::status::Mode;

pub(crate) const DEFAULT_DAYS: u64 = 7;

const DRAINED: &str = "holbuild-flat-action-locks-drained-v1\n";

pub(crate) struct Collection {
    cutoff: SystemTime,
    interval: Duration,
    in_place: bool,
    quiet: bool,
}

impl Collection {
    pub(crate) fn new(days: u64, quiet: bool) -> Self {
        let now = SystemTime::now();
        let cutoff = now
            .checked_sub(Duration::from_secs(days.saturating_mul(86400)))
            .unwrap_or(SystemTime::UNIX_EPOCH);
        let terminal = io::stderr().is_terminal();
        let interval = env::var("HOLBUILD_TEST_GC_PROGRESS_INTERVAL")
            .ok()
            .and_then(|value| value.parse::<f64>().ok())
            .and_then(|seconds| Duration::try_from_secs_f64(seconds).ok())
            .unwrap_or(Duration::from_secs(if terminal { 1 } else { 10 }));
        let ansi = env::var("TERM").is_ok_and(|term| !term.is_empty() && term != "dumb");
        Self {
            cutoff,
            interval,
            in_place: terminal && ansi,
            quiet,
        }
    }

    pub(crate) fn cache(&self, root: &Path, scope: GcScope) -> Result<()> {
        if !root.exists() {
            println!("cache not found: {}", root.display());
            return Ok(());
        }
        let Some(mut lock) = GcLock::acquire(root)? else {
            let path = root.join("locks/gc.lock");
            let owner = read_optional(&path.with_extension("lock.owner"))?.unwrap_or_default();
            bail!(
                "cache gc already running\nlock: {}\nowner: {}",
                path.display(),
                crate::lock::owner_summary(&owner)
            );
        };
        if scope == GcScope::Toolchains {
            let uses = self.toolchains(root)?;
            println!(
                "cache gc: removed toolchains={} toolchains-busy={}",
                uses.removed, uses.busy
            );
        } else {
            let counts = self.collect(&FileCache { root }, &mut lock.record)?;
            println!("cache gc: {counts}");
            if scope != GcScope::Actions {
                let removed = checkpoints::collect_store(root, self.cutoff)?;
                if removed > 0 {
                    eprintln!("checkpoint store gc: removed families={removed}");
                }
            }
        }
        Ok(())
    }

    fn collect(&self, cache: &FileCache<'_>, lock: &mut RecordLock) -> Result<Counts> {
        cache.reset_growth();
        let root = cache.root;
        let tmp = self.stale_children("tmp", &root.join("tmp"))?;
        let modules = self.stale_children("theory modules", &root.join("theory-modules"))?;
        let analysis = self.stale_children("analysis", &root.join("analysis"))?;
        let locks = self.legacy_locks(&root.join("locks"), lock)? + self.action_locks(root)?;
        let (actions, blobs) = self.collect_actions(cache)?;
        let toolchains = self.toolchains(root)?;
        let checkouts = self.checkouts(root)?;
        Ok(Counts {
            tmp,
            locks,
            actions,
            blobs,
            modules,
            analysis,
            toolchains,
            checkouts,
        })
    }

    fn collect_actions(&self, cache: &FileCache<'_>) -> Result<(usize, usize)> {
        let paths = children(&cache.root.join("blobs"))?;
        let mut candidates = BTreeSet::new();
        self.stage("blob candidates", &paths, |path| {
            if self.stale(path) {
                candidates.insert(path.to_path_buf());
            }
            Ok(false)
        })?;
        let actions = children(&cache.root.join("actions"))?;
        let removed = self.stage("actions", &actions, |path| {
            self.collect_action(cache, path, &mut candidates)
        })?;
        let swept = self.sweep_blobs(cache, &paths, &candidates)?;
        Ok((removed, swept))
    }

    fn sweep_blobs(
        &self,
        cache: &FileCache<'_>,
        paths: &[PathBuf],
        candidates: &BTreeSet<PathBuf>,
    ) -> Result<usize> {
        self.stage("blobs", paths, |path| {
            if candidates.contains(path) {
                cache.evict_blob(|| self.remove_stale(path))
            } else {
                Ok(false)
            }
        })
    }

    fn collect_action(
        &self,
        cache: &FileCache<'_>,
        path: &Path,
        candidates: &mut BTreeSet<PathBuf>,
    ) -> Result<bool> {
        if !fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir()) {
            return self.remove_stale(path);
        }
        let manifest = path.join("manifest");
        let time = modified(&manifest).or_else(|| modified(path));
        if time.is_some_and(|time| time < self.cutoff) {
            let moved = cache.mutate(|| {
                if modified(&manifest)
                    .or_else(|| modified(path))
                    .is_none_or(|time| time >= self.cutoff)
                {
                    return Ok(None);
                }
                let tmp = cache.root.join("tmp");
                fs::create_dir_all(&tmp)?;
                let trash = tempfile::tempdir_in(&tmp)?;
                cache.bump_generation()?;
                fs::rename(path, trash.path().join("action"))?;
                Ok(Some(trash))
            })?;
            if let Some(trash) = moved {
                remove(&trash.path().join("action"))?;
                return Ok(true);
            }
        }
        if !candidates.is_empty() {
            let text = read_optional(&manifest).with_context(|| {
                format!("could not read cache manifest: {}", manifest.display())
            })?;
            for blob in text.as_deref().into_iter().flat_map(blob_refs) {
                if Path::new(blob).file_name().is_some_and(|name| name == blob) {
                    let path = cache.blob(blob);
                    if candidates.remove(&path) {
                        touch(&path).ok();
                    }
                }
            }
        }
        Ok(false)
    }

    fn stale_children(&self, stage: &str, dir: &Path) -> Result<usize> {
        self.stage(stage, &children(dir)?, |path| self.remove_stale(path))
    }

    fn remove_stale(&self, path: &Path) -> Result<bool> {
        if self.stale(path) {
            remove(path)
        } else {
            Ok(false)
        }
    }

    fn stale(&self, path: &Path) -> bool {
        modified(path).is_some_and(|time| time < self.cutoff)
    }

    fn stage(
        &self,
        stage: &str,
        paths: &[PathBuf],
        mut collect: impl FnMut(&Path) -> Result<bool>,
    ) -> Result<usize> {
        let started = Instant::now();
        let in_place = self.in_place && !matches!(stage, "toolchains" | "checkouts");
        let mut next = self.interval;
        let mut progress = false;
        let mut removed = 0;
        for (index, path) in paths.iter().enumerate() {
            let result = collect(path);
            if result.is_err() && in_place && progress {
                eprintln!();
            }
            removed += usize::from(result?);
            let elapsed = started.elapsed();
            if !self.quiet && elapsed >= next {
                progress = true;
                next = elapsed + self.interval;
                let prefix = if in_place { "\r" } else { "" };
                let suffix = if in_place { "\x1b[K" } else { "\n" };
                eprint!(
                    "{prefix}cache gc: {stage}: {}/{} scanned, {removed} removed, {:.1}s{suffix}",
                    index + 1,
                    paths.len(),
                    elapsed.as_secs_f64()
                );
            }
        }
        if in_place && progress {
            eprintln!();
        }
        Ok(removed)
    }
}

struct GcLock {
    record: RecordLock,
    owner: PathBuf,
}

impl GcLock {
    fn acquire(root: &Path) -> Result<Option<Self>> {
        let dir = root.join("locks");
        let path = dir.join("gc.lock");
        let owner = path.with_extension("lock.owner");
        fs::create_dir_all(dir)?;
        if fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_dir()) {
            eprintln!(
                "holbuild: warning: removing obsolete directory cache gc lock: {}",
                path.display()
            );
            for entry in children(&path)? {
                remove(&entry)?;
            }
            match fs::remove_dir(&path) {
                Ok(()) => {}
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                    ) => {}
                Err(error) => return Err(error.into()),
            }
        }
        let Some(record) = RecordLock::try_exclusive(&path).with_context(|| {
            format!(
                "could not acquire cache gc lock: could not acquire lock: {}",
                path.display()
            )
        })?
        else {
            return Ok(None);
        };
        write_atomic(&owner, &crate::lock::owner_text("cache gc")?).ok();
        Ok(Some(Self { record, owner }))
    }
}

impl Drop for GcLock {
    fn drop(&mut self) {
        fs::remove_file(&self.owner).ok();
    }
}

#[derive(Default)]
struct Uses {
    removed: usize,
    busy: usize,
}

struct Counts {
    tmp: usize,
    locks: usize,
    actions: usize,
    blobs: usize,
    modules: usize,
    analysis: usize,
    toolchains: Uses,
    checkouts: Uses,
}

impl std::fmt::Display for Counts {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "removed tmp={} locks={} actions={} blobs={} modules={} analysis={} toolchains={} toolchains-busy={} checkouts={} checkouts-busy={}",
            self.tmp,
            self.locks,
            self.actions,
            self.blobs,
            self.modules,
            self.analysis,
            self.toolchains.removed,
            self.toolchains.busy,
            self.checkouts.removed,
            self.checkouts.busy
        )
    }
}

fn modified(path: &Path) -> Option<SystemTime> {
    fs::symlink_metadata(path).ok()?.modified().ok()
}

fn remove(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => {
            for entry in fs::read_dir(path)
                .with_context(|| format!("failed to remove cache path: {}", path.display()))?
            {
                remove(&entry?.path())?;
            }
            result_removed(fs::remove_dir(path), path)
        }
        Ok(_) => result_removed(fs::remove_file(path), path),
        Err(error) => result_removed(Err(error), path),
    }
}

fn result_removed(result: io::Result<()>, path: &Path) -> Result<bool> {
    match result {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => {
            Err(error).with_context(|| format!("failed to remove cache path: {}", path.display()))
        }
    }
}

pub(crate) struct ProjectWork<'a> {
    project: &'a Project,
    lock: Option<ProjectLock>,
    count: u64,
}

impl<'a> ProjectWork<'a> {
    pub(crate) fn build(project: &'a Project, lock: ProjectLock, count: u64) -> Self {
        Self {
            project,
            lock: Some(lock),
            count,
        }
    }

    pub(crate) fn import(project: &'a Project) -> Self {
        Self {
            project,
            lock: None,
            count: 0,
        }
    }
}

pub(crate) fn automatic(root: &Path, mode: Mode, work: Option<ProjectWork<'_>>) {
    let defaults = GcConfig::default();
    let config = work.as_ref().map_or(&defaults, |work| &work.project.gc);
    if !config.auto || env::var("HOLBUILD_AUTO_GC").as_deref() == Ok("0") {
        return;
    }
    let collection = Collection::new(DEFAULT_DAYS, matches!(mode, Mode::Quiet | Mode::Json));
    let project = work.map_or(Ok(()), |work| collection.automatic_project(work, root));
    let cache = collection.automatic_cache(root, config.cache_gb.get().saturating_mul(1 << 30));
    for error in [project, cache].into_iter().filter_map(Result::err) {
        let _ = mode.message_stderr(&format!(
            "holbuild: warning: automatic gc failed: {error:#}\n"
        ));
    }
}

impl Collection {
    fn automatic_cache(&self, root: &Path, threshold: u64) -> Result<()> {
        let cache = FileCache { root };
        if cache.growth() < threshold {
            return Ok(());
        }
        if let Some(mut lock) = GcLock::acquire(root)? {
            let result = self.collect(&cache, &mut lock.record)?;
            let removed = checkpoints::collect_store(root, self.cutoff)?;
            if !self.quiet && (result.removed() || removed > 0) {
                eprintln!("holbuild: automatic cache gc: {result} checkpoint-families={removed}");
            }
        }
        Ok(())
    }

    fn automatic_project(&self, work: ProjectWork<'_>, root: &Path) -> Result<()> {
        let ProjectWork {
            project,
            lock,
            count: built,
        } = work;
        let dir = project.holbuild_dir();
        let state = dir.join("gc.state");
        let lock = match lock {
            Some(_) => lock,
            None if state.try_exists()? => ProjectLock::try_acquire(&dir, "automatic gc")?,
            None => None,
        };
        let Some(_lock) = lock else {
            return Ok(());
        };
        let count = read_optional(&state)?
            .and_then(|text| text.trim().parse::<u64>().ok())
            .unwrap_or_default();
        let count = count.saturating_add(built);
        if count >= project.gc.project_builds.get() {
            let result = self.clean_project(&dir, root, project.checkpoint_limit_gb)?;
            if !self.quiet && result.removed() {
                eprintln!("holbuild: automatic project gc: {result}");
            }
        } else if built > 0 {
            write_atomic(&state, &format!("{count}\n"))?;
        }
        Ok(())
    }

    pub(crate) fn project(
        &self,
        project: &Project,
        root: &Path,
        max_gb: Option<u64>,
    ) -> Result<()> {
        let dir = project.holbuild_dir();
        let _lock = ProjectLock::acquire(&dir, "gc")?;
        let result =
            self.clean_project(&dir, root, max_gb.unwrap_or(project.checkpoint_limit_gb))?;
        println!("project clean: {result}");
        Ok(())
    }

    fn clean_project(&self, dir: &Path, root: &Path, max_gb: u64) -> Result<ProjectCounts> {
        write_atomic(&dir.join("gc.state"), "0\n")?;
        let stage = self.stale_children("stage", &dir.join("stage"))?;
        let logs = self.stale_children("logs", &dir.join("logs"))?;
        let action_specs = self.stale_children("action-specs", &dir.join("action-specs"))?
            + self.stale_children("action-deps", &dir.join("action-deps"))?;
        let run_specs = self.stale_children("run-specs", &dir.join("run-specs"))?;
        let checkpoints =
            checkpoints::collect_project(&dir.join("checkpoints"), root, self.cutoff, max_gb)?;
        Ok(ProjectCounts {
            stage,
            logs,
            action_specs,
            run_specs,
            checkpoints,
        })
    }
}

impl Counts {
    fn removed(&self) -> bool {
        [
            self.tmp,
            self.locks,
            self.actions,
            self.blobs,
            self.modules,
            self.analysis,
            self.toolchains.removed,
            self.checkouts.removed,
        ]
        .into_iter()
        .any(|count| count > 0)
    }
}

struct ProjectCounts {
    stage: usize,
    logs: usize,
    action_specs: usize,
    run_specs: usize,
    checkpoints: checkpoints::Report,
}

impl ProjectCounts {
    fn removed(&self) -> bool {
        [self.stage, self.logs, self.action_specs, self.run_specs]
            .into_iter()
            .any(|count| count > 0)
            || self.checkpoints.changed()
    }
}

impl std::fmt::Display for ProjectCounts {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "removed stage={} logs={} action_specs={} run_specs={} {}",
            self.stage, self.logs, self.action_specs, self.run_specs, self.checkpoints
        )
    }
}

impl Collection {
    fn legacy_locks(&self, dir: &Path, lock: &mut RecordLock) -> Result<usize> {
        let conventional = || fs::symlink_metadata(dir).is_ok_and(|metadata| metadata.nlink() == 2);
        if conventional() && lock.has_marker()? {
            return Ok(0);
        }
        if lock.has_marker()? {
            lock.write_marker("")?;
        }
        let mut survived = false;
        let paths: Vec<_> = children(dir)?
            .into_iter()
            .filter(|path| name(path).is_some_and(|name| name.starts_with("action-")))
            .collect();
        let removed = self.stage("locks", &paths, |path| {
            let removed = if fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir()) {
                self.remove_stale(path)?
            } else {
                remove_unheld(path)?
            };
            survived |= !removed;
            Ok(removed)
        })?;
        if !survived && conventional() {
            lock.write_marker(DRAINED)?;
        }
        Ok(removed)
    }

    fn action_locks(&self, root: &Path) -> Result<usize> {
        let mut paths = Vec::new();
        for shard in children(&root.join("action-locks"))? {
            paths.extend(children(&shard)?);
        }
        self.stage("action locks", &paths, |path| {
            if self.stale(path) {
                remove_unheld(path)
            } else {
                Ok(false)
            }
        })
    }

    fn toolchains(&self, root: &Path) -> Result<Uses> {
        let dir = root.join("hol-toolchains");
        if !fs::symlink_metadata(&dir).is_ok_and(|metadata| metadata.is_dir()) {
            return Ok(Uses::default());
        }
        let trash = dir.join(".trash");
        self.stage("toolchain-trash", &children(&trash)?, remove)?;
        self.entries("toolchains", &dir, &trash, "hol-toolchain-")
    }

    fn checkouts(&self, root: &Path) -> Result<Uses> {
        let dir = root.join("git/checkouts");
        let trash = dir.join(".trash");
        self.stage("checkout-trash", &children(&trash)?, remove)?;
        self.entries("checkouts", &dir, &trash, "")
    }

    fn entries(&self, stage: &str, dir: &Path, trash: &Path, prefix: &str) -> Result<Uses> {
        let paths: Vec<_> = children(dir)?
            .into_iter()
            .filter(|path| {
                name(path).is_some_and(|name| !name.starts_with('.'))
                    && fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir())
            })
            .collect();
        let mut busy = 0;
        let removed = self.stage(stage, &paths, |path| {
            let outcome = self.retire(path, trash, prefix)?;
            busy += usize::from(outcome == Retired::Busy);
            Ok(outcome == Retired::Removed)
        })?;
        Ok(Uses { removed, busy })
    }

    fn retire(&self, path: &Path, trash: &Path, prefix: &str) -> Result<Retired> {
        let entry = name(path).expect("child name");
        let checkout = prefix.is_empty();
        let marker = if checkout {
            path.with_file_name(format!("{entry}.last-used"))
        } else {
            path.join("last-used")
        };
        let stale = || {
            modified(&marker)
                .or_else(|| modified(&path.join("build.ok")))
                .or_else(|| modified(path))
                .is_some_and(|time| time < self.cutoff)
        };
        if !stale() {
            return Ok(Retired::Kept);
        }
        let locks = path.with_file_name(".locks");
        fs::create_dir_all(&locks)?;
        let key = format!("{prefix}{entry}.lock");
        let lock = locks.join(&key);
        if !checkout {
            remove_obsolete_lock_dir(&lock, "HOL toolchain")?;
        }
        let Some(_entry) = RecordLock::try_exclusive(&lock)? else {
            return Ok(Retired::Busy);
        };
        let usage = if checkout {
            format!("{entry}.usage")
        } else {
            format!("{key}.usage")
        };
        let Some(_usage) = RecordLock::try_exclusive(&locks.join(usage))? else {
            return Ok(Retired::Busy);
        };
        let mutation = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(locks.join(format!("{key}.mutation")))?;
        if mutation.try_lock().is_err() {
            return Ok(Retired::Busy);
        }
        if !stale() {
            return Ok(Retired::Kept);
        }
        fs::create_dir_all(trash)?;
        let holding = tempfile::tempdir_in(trash)?;
        let dest = holding.path().join(entry);
        fs::rename(path, &dest)?;
        remove(&dest)?;
        if checkout {
            fs::remove_file(marker).ok();
        }
        Ok(Retired::Removed)
    }
}

#[derive(PartialEq, Eq)]
enum Retired {
    Kept,
    Busy,
    Removed,
}

fn name(path: &Path) -> Option<&str> {
    path.file_name()?.to_str()
}

fn remove_unheld(path: &Path) -> Result<bool> {
    if !fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_file()) {
        return Ok(false);
    }
    match RecordLock::try_existing(path) {
        Ok(Some(lock)) if lock.at_path(path) => remove(path),
        Ok(_) => Ok(false),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::fs::{self, File, FileTimes};
    use std::time::Duration;

    use holbuild_core::sha256_hex;

    use super::{Collection, DEFAULT_DAYS, FileCache};
    use crate::fs_cache::CacheEntry;

    #[test]
    fn automatic_collection_sums_the_journal_and_resets_it_on_collection() {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let cache = FileCache { root };
        let collection = Collection::new(DEFAULT_DAYS, true);
        let blob = cache.blob("dead");
        fs::create_dir_all(blob.parent().unwrap()).unwrap();
        let file = File::create(&blob).unwrap();
        let old = collection
            .cutoff
            .checked_sub(Duration::from_secs(1))
            .unwrap();
        file.set_times(FileTimes::new().set_modified(old)).unwrap();

        let journal = root.join("locks/gc-growth.journal");
        fs::create_dir_all(journal.parent().unwrap()).unwrap();
        fs::write(&journal, "6\n").unwrap();
        collection.automatic_cache(root, 10).unwrap();
        assert!(blob.exists());
        assert_eq!(fs::read_to_string(&journal).unwrap(), "6\n");

        fs::write(&journal, "6\n6\n").unwrap();
        collection.automatic_cache(root, 10).unwrap();
        assert!(!blob.exists());
        assert_eq!(fs::read_to_string(&journal).unwrap(), "0\n");

        fs::write(&journal, "20\n").unwrap();
        collection.automatic_cache(root, 10).unwrap();
        assert_eq!(fs::read_to_string(&journal).unwrap(), "0\n");
    }

    #[test]
    fn final_sweep_keeps_a_reused_blob_even_if_it_was_a_stale_candidate() {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let collection = Collection::new(DEFAULT_DAYS, true);
        let cache = FileCache { root };
        let contents = "reused output\n";
        let hash = sha256_hex(contents);
        let source = root.join("output");
        fs::write(&source, contents).unwrap();
        let blob = cache.blob(&hash);
        fs::create_dir_all(blob.parent().unwrap()).unwrap();
        fs::copy(&source, &blob).unwrap();
        let stale = collection
            .cutoff
            .checked_sub(Duration::from_secs(1))
            .unwrap();
        let set_stale = || {
            File::open(&blob)
                .unwrap()
                .set_times(FileTimes::new().set_modified(stale))
                .unwrap();
            assert!(collection.stale(&blob));
        };
        let paths = [blob.clone()];
        let candidates = BTreeSet::from([blob.clone()]);
        let key = sha256_hex("reuser");
        let action = CacheEntry::theory(key.clone(), format!(
            "holbuild-cache-action-v4\ninput_key={key}\nkind=theory\nproof-timeout=none\nload-metadata-v1\nblob sig {hash}\nblob sml {hash}\nblob dat {hash}\n"
        )).unwrap();
        set_stale();
        cache.publish_blob(&hash, &source).unwrap();
        cache.put(&action).unwrap();
        assert_eq!(
            collection.sweep_blobs(&cache, &paths, &candidates).unwrap(),
            0
        );
        set_stale();
        cache.put(&action).unwrap();
        assert_eq!(
            collection.sweep_blobs(&cache, &paths, &candidates).unwrap(),
            0
        );
        assert_eq!(fs::read_to_string(blob).unwrap(), contents);
        cache.reset_growth();
    }
}

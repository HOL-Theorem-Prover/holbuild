use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use holbuild_core::file_sha256;
use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};

use crate::cli::Invocation;
use crate::project_inputs::{MANIFESTS, ProjectInputs};

type WatchEvent = Option<notify::Result<Event>>;

pub(crate) fn build(
    invocation: &Invocation,
    mut run: impl FnMut(&Invocation) -> Result<()>,
) -> Result<()> {
    let root = ProjectInputs::find_root(invocation.source_dir.as_deref())?.canonicalize()?;
    let (wake, events) = mpsc::channel::<WatchEvent>();
    let shutdown = wake.clone();
    ctrlc::set_handler(move || {
        let _ = shutdown.send(None);
    })?;
    let mut paths = Paths::new(root);
    paths.refresh();
    loop {
        let roots = paths.watch_roots();
        let mut watcher = subscribe(&roots, wake.clone())?;
        let before = paths.snapshot();
        if let Err(error) = run(invocation) {
            eprintln!("holbuild: warning: build failed: {error:#}");
        }
        paths.refresh();
        let current_roots = paths.watch_roots();
        if current_roots != roots {
            watcher = subscribe(&current_roots, wake.clone())?;
        }
        for event in events.try_iter() {
            unwrap_event(event)?;
        }
        if before != paths.snapshot() {
            eprintln!("holbuild: warning: project inputs changed during the build; rebuilding");
            continue;
        }
        eprintln!(
            "holbuild: warning: watching {} project path(s); waiting for changes",
            paths.paths.len()
        );
        await_change(&paths, &events)?;
        drop(watcher);
    }
}

fn subscribe(
    roots: &[(PathBuf, RecursiveMode)],
    sender: mpsc::Sender<WatchEvent>,
) -> Result<RecommendedWatcher> {
    let mut watcher = notify::recommended_watcher(move |event| {
        let _ = sender.send(Some(event));
    })?;
    for (root, mode) in roots {
        watcher
            .watch(root, *mode)
            .with_context(|| format!("could not watch {}", root.display()))?;
    }
    Ok(watcher)
}

fn await_change(paths: &Paths, events: &mpsc::Receiver<WatchEvent>) -> Result<()> {
    loop {
        let event = unwrap_event(events.recv()?)?;
        if !matches!(event.kind, EventKind::Access(_))
            && event.paths.iter().any(|path| paths.includes(path))
        {
            break;
        }
    }
    let deadline = Instant::now() + Duration::from_millis(250);
    while let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
        let Ok(event) = events.recv_timeout(remaining) else {
            break;
        };
        unwrap_event(event)?;
    }
    Ok(())
}

fn unwrap_event(event: WatchEvent) -> Result<Event> {
    let Some(event) = event else {
        bail!("interrupted")
    };
    Ok(event?)
}

struct Paths {
    root: PathBuf,
    paths: Vec<Input>,
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Input {
    File(PathBuf),
    Sources(PathBuf),
    Extra(PathBuf),
    Glob { root: PathBuf, pattern: String },
}

impl Paths {
    fn new(root: PathBuf) -> Self {
        let paths = MANIFESTS
            .iter()
            .map(|name| Input::File(root.join(name)))
            .collect();
        Self { root, paths }
    }

    fn refresh(&mut self) {
        let Ok(project) = ProjectInputs::read(&self.root) else {
            return;
        };
        let mut inputs = Self::new(self.root.clone()).paths;
        if project.members().is_empty() {
            inputs.push(Input::Sources(self.root.clone()));
        }
        inputs.extend(project.members().iter().map(|member| {
            let path = normalize(&self.root.join(member));
            if path
                .extension()
                .is_some_and(|ext| ext == "sml" || ext == "sig")
            {
                Input::File(path)
            } else {
                Input::Sources(path)
            }
        }));
        inputs.extend(
            project
                .declared_inputs()
                .map(|path| Input::extra(&self.root, path)),
        );
        inputs.extend(
            project
                .sources()
                .unwrap_or_default()
                .into_iter()
                .flat_map(|source| source_inputs(&source.path)),
        );
        inputs.sort_unstable();
        inputs.dedup();
        self.paths = inputs;
    }

    fn watch_roots(&self) -> Vec<(PathBuf, RecursiveMode)> {
        let mut roots = BTreeMap::new();
        for input in &self.paths {
            let (path, mode) = input.watch_root();
            if let Some(path) = path.ancestors().find(|ancestor| ancestor.is_dir()) {
                roots
                    .entry(path.to_path_buf())
                    .and_modify(|previous| {
                        if mode == RecursiveMode::Recursive {
                            *previous = mode;
                        }
                    })
                    .or_insert(mode);
            }
        }
        let recursive: BTreeSet<_> = roots
            .iter()
            .filter_map(|(path, mode)| (*mode == RecursiveMode::Recursive).then_some(path.clone()))
            .collect();
        roots
            .into_iter()
            .filter(|(path, _)| {
                !path
                    .ancestors()
                    .skip(1)
                    .any(|parent| recursive.contains(parent))
            })
            .collect()
    }

    fn includes(&self, path: &Path) -> bool {
        self.paths.iter().any(|input| input.includes(path))
    }

    fn snapshot(&self) -> BTreeMap<PathBuf, String> {
        let mut files = BTreeSet::new();
        for input in &self.paths {
            input.files(&mut files);
        }
        files
            .into_iter()
            .filter_map(|path| file_sha256(&path).ok().map(|hash| (path, hash)))
            .collect()
    }
}

impl Input {
    fn extra(base: &Path, path: &str) -> Self {
        let Some(wildcard) = path.find(['*', '?']) else {
            return Self::Extra(normalize(&base.join(path)));
        };
        let (parent, _) = path[..wildcard].rsplit_once('/').unwrap_or(("", ""));
        let root = normalize(&base.join(parent));
        let pattern = normalize(&base.join(path)).to_string_lossy().into_owned();
        Self::Glob { root, pattern }
    }

    fn watch_root(&self) -> (&Path, RecursiveMode) {
        match self {
            Self::File(path) => (path.parent().unwrap_or(path), RecursiveMode::NonRecursive),
            Self::Sources(path) | Self::Extra(path) | Self::Glob { root: path, .. } => {
                (path, RecursiveMode::Recursive)
            }
        }
    }

    fn includes(&self, path: &Path) -> bool {
        let (base, _) = self.watch_root();
        if let Self::File(file) = self {
            return path == file || file.starts_with(path);
        }
        if path.starts_with(base) && path.strip_prefix(base).is_ok_and(|rel| !skipped(rel)) {
            return true;
        }
        base.starts_with(path)
    }

    fn files(&self, files: &mut BTreeSet<PathBuf>) {
        match self {
            Self::File(path) => {
                files.insert(path.clone());
            }
            Self::Sources(root) => {
                collect(
                    root,
                    &|path| {
                        path.extension()
                            .is_some_and(|ext| matches!(ext.to_str(), Some("sml" | "sig")))
                    },
                    files,
                );
            }
            Self::Extra(root) => collect(root, &|_| true, files),
            Self::Glob { root, pattern } => collect(
                root,
                &|path| {
                    crate::project::wildcard_match(
                        pattern.as_bytes(),
                        path.as_os_str().as_encoded_bytes(),
                    )
                },
                files,
            ),
        }
    }
}

fn skipped(path: &Path) -> bool {
    path.iter()
        .any(|name| name == ".git" || name == ".holbuild" || name == "_build")
}

fn collect(root: &Path, accept: &impl Fn(&Path) -> bool, files: &mut BTreeSet<PathBuf>) {
    if root.is_file() {
        if accept(root) {
            files.insert(root.to_path_buf());
        }
    } else if let Ok(entries) = fs::read_dir(root) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !skipped(Path::new(&entry.file_name()))
                && entry.file_type().is_ok_and(|kind| !kind.is_symlink())
            {
                collect(&path, accept, files);
            }
        }
    }
}

fn normalize(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        match component {
            std::path::Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

fn source_inputs(source: &Path) -> Vec<Input> {
    let Some(base) = source.parent() else {
        return Vec::new();
    };
    let Ok(text) = fs::read_to_string(source) else {
        return Vec::new();
    };
    crate::source_directives::extra_deps(&text)
        .into_iter()
        .map(|path| Input::extra(base, &path))
        .collect()
}

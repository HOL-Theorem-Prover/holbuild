use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::Duration;

use anyhow::{Context, Result, bail};

use crate::ahead_prediction::Predictor;
use crate::files::write_atomic;
use crate::kv;
use crate::outline::{Outline, OutlineView, map_loads};
use crate::outputs::{hol_objs_copy, load_stem, ordered_generated_loads, ordered_load_names};
use crate::plan::Plan;
use crate::prelude::sml_string;

const PAUSE: Duration = Duration::from_millis(50);
const MANIFESTS: [&str; 2] = ["ui", "uo"];

pub(crate) enum Arrival {
    Ready {
        index: usize,
        outline: Option<Arc<Outline>>,
        inherited: OutlineView,
    },
    Dropped(String),
}

pub(crate) struct AheadWork<'a> {
    pub(crate) parents: Vec<usize>,
    pub(crate) arrivals: Mutex<mpsc::Receiver<Arrival>>,
    pub(crate) waiting: &'a (dyn Fn(usize) + Sync),
}

#[derive(Debug)]
pub(crate) struct Abandoned(pub(crate) String);

impl std::fmt::Display for Abandoned {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        output.write_str(&self.0)
    }
}

impl std::error::Error for Abandoned {}

pub(crate) struct Ahead<'a> {
    work: &'a AheadWork<'a>,
    dir: tempfile::TempDir,
    parents: BTreeMap<usize, Parent>,
}

struct Parent {
    installed: PathBuf,
    stand_in: PathBuf,
    name: String,
}

impl<'a> Ahead<'a> {
    pub(crate) fn new(
        work: &'a AheadWork<'a>,
        plan: &Plan<'_>,
        outline_dir: &Path,
    ) -> io::Result<Self> {
        fs::create_dir_all(outline_dir)?;
        let dir = tempfile::Builder::new()
            .prefix("ahead-")
            .tempdir_in(outline_dir)?;
        let parents = work
            .parents
            .iter()
            .map(|&index| {
                let source = plan.nodes[index].source;
                let name = source.logical.clone();
                (
                    index,
                    Parent {
                        installed: load_stem(source),
                        stand_in: dir.path().join("stand-in").join(&name),
                        name,
                    },
                )
            })
            .collect();
        Ok(Self { work, dir, parents })
    }

    pub(crate) fn dir(&self) -> &Path {
        self.dir.path()
    }

    pub(crate) fn loads(&self, view: &OutlineView, loads: Vec<String>) -> Vec<String> {
        let mut loads = map_loads(view, loads);
        for load in &mut loads {
            if let Some(parent) = self
                .parents
                .values()
                .find(|p| p.installed == Path::new(load))
            {
                *load = parent.stand_in.display().to_string();
            }
        }
        loads
    }

    pub(crate) fn release(
        &self,
        context: &PredictionContext<'_>,
        view: &mut OutlineView,
        finished: &AtomicBool,
    ) -> Result<()> {
        self.await_marker("base-loaded", finished)?;
        let report = fs::read_to_string(self.dir().join("base-loaded"))?;
        let mut predictor = Predictor::new(context.stage, context.holdir, &report);
        for &index in &self.work.parents {
            let parent = &self.parents[&index];
            self.predict(&mut predictor, context.plan, view, index)
                .with_context(|| format!("cannot predict the load manifest of {}", parent.name))?;
        }
        self.mark("stand-ins")?;
        self.deliver(view, finished)?;
        self.await_marker("finishing", finished)?;
        self.replace_stand_ins()?;
        self.mark("ready")?;
        Ok(())
    }

    pub(crate) fn abandoned(&self) -> Option<Abandoned> {
        fs::read_to_string(self.dir().join("abandoned"))
            .ok()
            .map(Abandoned)
    }

    fn predict(
        &self,
        predictor: &mut Predictor<'_>,
        plan: &Plan<'_>,
        view: &OutlineView,
        index: usize,
    ) -> Result<()> {
        let node = &plan.nodes[index];
        let parent = &self.parents[&index];
        let source = fs::read_to_string(&node.source.path)?;
        let loads = self.loads(view, ordered_load_names(plan, node));
        let names = predictor.load_names(&parent.name, loads, &source)?;
        let ordered = self.loads(view, ordered_generated_loads(plan, names)?);
        parent.write_stand_in(self.dir(), ordered)?;
        Ok(())
    }

    fn deliver(&self, view: &mut OutlineView, finished: &AtomicBool) -> Result<()> {
        let receiver = self
            .work
            .arrivals
            .lock()
            .map_err(|_| io::Error::other("ahead arrival receiver panicked"))?;
        let mut pending = self.parents.keys().copied().collect::<BTreeSet<_>>();
        let mut waiting = BTreeSet::new();
        while !pending.is_empty() {
            for &index in &pending {
                if self
                    .dir()
                    .join(format!("waiting-{}", self.parents[&index].name))
                    .is_file()
                    && waiting.insert(index)
                {
                    (self.work.waiting)(index);
                }
            }
            match receiver.recv_timeout(PAUSE) {
                Ok(Arrival::Ready {
                    index,
                    outline,
                    inherited,
                }) => {
                    let parent = &self.parents[&index];
                    let stem = outline
                        .as_ref()
                        .map_or_else(|| parent.installed.clone(), |o| PathBuf::from(o.stem()));
                    parent.deliver(self.dir(), &stem)?;
                    pending.remove(&index);
                    view.extend(inherited);
                    view.extend(outline.map(|o| (index, o)));
                }
                Ok(Arrival::Dropped(reason)) => return Err(Abandoned(reason).into()),
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    return Err(Abandoned("the attempt was dropped".to_owned()).into());
                }
                Err(mpsc::RecvTimeoutError::Timeout) => self.check_child(finished)?,
            }
        }
        Ok(())
    }

    fn replace_stand_ins(&self) -> io::Result<()> {
        for parent in self.parents.values() {
            for extension in MANIFESTS {
                parent.write_manifest(
                    extension,
                    &fs::read(parent.announcement(self.dir(), extension))?,
                )?;
            }
        }
        Ok(())
    }

    fn await_marker(&self, name: &str, finished: &AtomicBool) -> Result<()> {
        while !self.dir().join(name).is_file() {
            self.check_child(finished)?;
            thread::sleep(PAUSE);
        }
        Ok(())
    }

    fn check_child(&self, finished: &AtomicBool) -> Result<()> {
        if let Some(reason) = self.abandoned() {
            return Err(reason.into());
        }
        if finished.load(Ordering::Acquire) {
            bail!("the child stopped before its parents arrived");
        }
        Ok(())
    }

    fn mark(&self, name: &str) -> io::Result<()> {
        write_atomic(&self.dir().join(name), "")
    }
}

pub(crate) struct PredictionContext<'a> {
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) stage: &'a Path,
    pub(crate) holdir: &'a Path,
}

impl Parent {
    fn announcement(&self, dir: &Path, extension: &str) -> PathBuf {
        dir.join(format!("{}.{extension}", self.name))
    }

    fn deliver(&self, dir: &Path, stem: &Path) -> io::Result<()> {
        for extension in MANIFESTS {
            fs::copy(
                stem.with_added_extension(extension),
                self.announcement(dir, extension),
            )?;
        }
        write_atomic(&dir.join(format!("arrived-{}", self.name)), "")
    }

    fn write_stand_in(&self, dir: &Path, mut loads: Vec<String>) -> io::Result<()> {
        let enter = dir.join(format!("{}-enter.sml", self.name));
        let wait = dir.join(format!("{}-wait.sml", self.name));
        let name = sml_string(&self.name);
        let manifest = |ext| sml_string(&self.announcement(dir, ext).to_string_lossy());
        write_atomic(
            &enter,
            &format!("val _ = HolbuildAheadLoad.enter {name};\n"),
        )?;
        write_atomic(
            &wait,
            &format!(
                "val _ = HolbuildAheadLoad.wait {{parent = {name}, ui = {}, uo = {}}};\n",
                manifest("ui"),
                manifest("uo"),
            ),
        )?;
        loads.insert(0, enter.display().to_string());
        loads.push(wait.display().to_string());
        self.write_manifest("ui", b"")?;
        self.write_manifest("uo", kv::render(&loads).as_bytes())
    }

    fn write_manifest(&self, extension: &str, text: &[u8]) -> io::Result<()> {
        let path = self.stand_in.with_added_extension(extension);
        let remapped = hol_objs_copy(&path);
        fs::create_dir_all(remapped.parent().unwrap_or(Path::new(".")))?;
        fs::write(path, text)?;
        fs::write(remapped, text)
    }
}

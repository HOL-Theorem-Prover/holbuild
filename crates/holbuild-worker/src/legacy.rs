use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use holbuild_core::{RecordLock, ReleaseVersion, remove_if_present, write_atomic};

use super::config::MIN_CONE_RECORD_RELEASE;

pub(super) struct Legacy {
    directory: PathBuf,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    running: usize,
    owed: bool,
    lock: Option<RecordLock>,
}

pub(super) struct LegacyAction(Arc<Legacy>);

impl Legacy {
    pub(super) fn new(cache: &Path, records: bool) -> Arc<Self> {
        let legacy = Arc::new(Self {
            directory: cache.join("action-locks"),
            state: Mutex::default(),
        });
        if !records {
            let mut state = legacy.state.lock().expect("legacy guard");
            state.owed = true;
            if let Err(error) = legacy.hold(&mut state) {
                eprintln!("not holding the legacy manifest lock: {error}");
            }
            legacy.settle(&mut state);
        }
        legacy
    }

    pub(super) fn records(&self) -> bool {
        let mut state = self.state.lock().expect("legacy guard");
        self.settle(&mut state);
        !state.owed
    }

    pub(super) fn enter(
        self: &Arc<Self>,
        version: ReleaseVersion,
    ) -> io::Result<Option<LegacyAction>> {
        if version >= MIN_CONE_RECORD_RELEASE {
            return Ok(None);
        }
        let mut state = self.state.lock().expect("legacy guard");
        self.hold(&mut state)?;
        if state.running == 0 {
            state.owed = true;
        }
        if state.owed {
            self.bump()?;
            state.owed = false;
        }
        state.running += 1;
        Ok(Some(LegacyAction(Arc::clone(self))))
    }

    fn hold(&self, state: &mut State) -> io::Result<()> {
        if state.lock.is_none() {
            fs::create_dir_all(&self.directory)?;
            state.lock = Some(RecordLock::shared(
                &self.directory.join("legacy-manifests.lock"),
            )?);
        }
        Ok(())
    }

    fn settle(&self, state: &mut State) {
        if state.owed {
            match self.bump() {
                Ok(()) => state.owed = false,
                Err(error) => eprintln!("cone records stay off: {error}"),
            }
        }
        if state.running == 0 && !state.owed {
            state.lock = None;
        }
    }

    fn bump(&self) -> io::Result<()> {
        let _lock = RecordLock::exclusive(&self.directory.join("manifests.lock"))?;
        let path = self.directory.join("manifests.generation");
        if write_atomic(&path, &uuid::Uuid::new_v4().simple().to_string()).is_err() {
            remove_if_present(&path)?;
        }
        Ok(())
    }
}

impl Drop for LegacyAction {
    fn drop(&mut self) {
        let mut state = self.0.state.lock().expect("legacy guard");
        state.running -= 1;
        state.owed |= state.running == 0;
        self.0.settle(&mut state);
    }
}

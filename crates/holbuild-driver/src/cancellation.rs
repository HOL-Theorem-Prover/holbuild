use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};

use anyhow::{Result, bail};
use holbuild_core::Canceller;

#[derive(Default)]
pub(crate) struct Cancellation {
    stopped: AtomicBool,
    children: Mutex<BTreeMap<PathBuf, Canceller>>,
}

impl Cancellation {
    pub(crate) fn stop(&self) {
        let children = self.children.lock().unwrap_or_else(PoisonError::into_inner);
        self.stopped.store(true, Ordering::Release);
        for child in children.values() {
            child.cancel();
        }
    }

    pub(crate) fn stop_child(&self, path: &Path) {
        let children = self.children.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(child) = children.get(path) {
            child.cancel();
        }
    }

    pub(crate) fn stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }

    pub(crate) fn check(&self) -> Result<()> {
        if self.stopped() {
            bail!("build stopped");
        }
        Ok(())
    }

    pub(crate) fn register<'a>(
        &'a self,
        path: &'a Path,
        child: Canceller,
    ) -> ChildRegistration<'a> {
        let mut children = self.children.lock().unwrap_or_else(PoisonError::into_inner);
        if self.stopped() {
            child.cancel();
        } else {
            children.insert(path.to_owned(), child);
        }
        ChildRegistration { parent: self, path }
    }
}

pub(crate) struct ChildRegistration<'a> {
    parent: &'a Cancellation,
    path: &'a Path,
}

impl Drop for ChildRegistration<'_> {
    fn drop(&mut self) {
        self.parent
            .children
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(self.path);
    }
}

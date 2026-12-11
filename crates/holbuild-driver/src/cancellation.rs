use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use anyhow::{Result, bail};
use holbuild_core::{Canceller, Supervised};
use signal_hook::consts::{SIGINT, SIGTERM};
use signal_hook::iterator::{Handle, Signals};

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

    pub(crate) fn launch<'a>(
        &'a self,
        path: &'a Path,
        spawn: impl FnOnce() -> io::Result<Supervised>,
    ) -> Result<(Supervised, ChildRegistration<'a>)> {
        let mut children = self.children.lock().unwrap_or_else(PoisonError::into_inner);
        self.check()?;
        let child = spawn()?;
        children.insert(path.to_owned(), child.canceller());
        Ok((child, ChildRegistration { parent: self, path }))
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

pub(crate) struct Interrupt {
    handle: Handle,
    stopped: Arc<AtomicBool>,
    notices: Receiver<()>,
    worker: Option<JoinHandle<()>>,
}

impl Interrupt {
    pub(crate) fn install(on_stop: impl FnOnce() + Send + 'static) -> Result<Self> {
        let mut signals = Signals::new([SIGINT, SIGTERM])?;
        let handle = signals.handle();
        let stopped = Arc::new(AtomicBool::new(false));
        let mark = stopped.clone();
        let (notify, notices) = mpsc::channel();
        let worker = thread::spawn(move || {
            if signals.forever().next().is_some() {
                mark.store(true, Ordering::Release);
                on_stop();
                let _ = notify.send(());
            }
        });
        Ok(Self {
            handle,
            stopped,
            notices,
            worker: Some(worker),
        })
    }

    pub(crate) fn stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }

    pub(crate) fn delay(&self, duration: Duration) -> Result<()> {
        let _ = self.notices.recv_timeout(duration);
        if self.stopped() {
            bail!("interrupted");
        }
        Ok(())
    }
}

impl Drop for Interrupt {
    fn drop(&mut self) {
        self.handle.close();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::Cancellation;

    #[test]
    fn cancelled_scope_starts_no_child() {
        let cancelled = Cancellation::default();
        cancelled.stop();
        let launch = cancelled.launch(Path::new("analyser"), || {
            panic!("launched after cancellation")
        });
        assert!(launch.is_err());
        assert!(cancelled.children.lock().unwrap().is_empty());
        assert!(Cancellation::default().check().is_ok());
    }
}

use std::io;
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Instant;

use super::child::Running;
use super::lifecycle::{Drain, Wake};

#[derive(Default)]
pub(super) struct Reaper {
    child: Option<Background>,
}

struct Background {
    thread: JoinHandle<()>,
    stop: Arc<Wake>,
}

impl Reaper {
    pub(super) fn hand(
        &mut self,
        child: Running,
        deadline: Instant,
        drain: Arc<Drain>,
    ) -> io::Result<()> {
        self.stop();
        let stop = Arc::new(Wake::new()?);
        let cancel = Arc::clone(&stop);
        let thread = thread::spawn(move || child.finish_background(deadline, &cancel, &drain));
        self.child = Some(Background { thread, stop });
        Ok(())
    }

    pub(super) fn stop_soon(&self) {
        if let Some(background) = &self.child {
            background.stop.notify();
        }
    }

    pub(super) fn stop(&mut self) {
        self.stop_soon();
        if let Some(background) = self.child.take() {
            background.thread.join().ok();
        }
    }

    pub(super) fn busy(&self) -> bool {
        self.child
            .as_ref()
            .is_some_and(|job| !job.thread.is_finished())
    }
}

impl Drop for Reaper {
    fn drop(&mut self) {
        self.stop();
    }
}

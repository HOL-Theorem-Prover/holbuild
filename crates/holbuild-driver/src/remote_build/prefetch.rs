use std::cell::RefCell;
use std::collections::BTreeSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};

use holbuild_core::{CacheClient, HttpClient};

use crate::scheduler::Build;

pub(super) struct Prefetch {
    ready: Sender<usize>,
    seen: RefCell<BTreeSet<usize>>,
    http: HttpClient,
}

pub(super) struct Work {
    ready: Mutex<Receiver<usize>>,
    cache: CacheClient,
}

impl Prefetch {
    pub(super) fn channel(cache: &CacheClient) -> (Self, Work) {
        let (sender, receiver) = mpsc::channel();
        let http = HttpClient::new();
        let work = Work {
            ready: Mutex::new(receiver),
            cache: cache.with_transport(http.clone()),
        };
        (
            Self {
                ready: sender,
                seen: RefCell::default(),
                http,
            },
            work,
        )
    }

    pub(super) fn add(&self, index: usize) {
        if self.seen.borrow_mut().insert(index) {
            let _ = self.ready.send(index);
        }
    }
}

impl Drop for Prefetch {
    fn drop(&mut self) {
        self.http.clone().cancel();
    }
}

impl Work {
    pub(super) fn run(&self, build: &Build<'_>, stopped: &AtomicBool) {
        while !stopped.load(Ordering::Acquire) {
            let Ok(index) = self.ready.lock().expect("prefetch queue").recv() else {
                return;
            };
            if !stopped.load(Ordering::Acquire) {
                build.prefetch(index, Some(&self.cache));
            }
        }
    }
}

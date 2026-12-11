use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::thread;

pub(crate) fn while_running<T>(
    items: &[usize],
    width: usize,
    prefetch: impl Fn(usize) + Sync,
    build: impl FnOnce() -> T,
) -> T {
    let count = items.len().min(width);
    let next = AtomicUsize::new(0);
    let stopped = AtomicBool::new(false);
    let worker = || {
        while !stopped.load(Ordering::Acquire) {
            let Some(&item) = items.get(next.fetch_add(1, Ordering::Relaxed)) else {
                break;
            };
            prefetch(item);
        }
    };
    thread::scope(|scope| {
        for _ in 0..count {
            scope.spawn(worker);
        }
        let result = build();
        stopped.store(true, Ordering::Release);
        result
    })
}

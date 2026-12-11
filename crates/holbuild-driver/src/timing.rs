use std::env;
use std::fs::{File, OpenOptions};
use std::io::{self, Write as _};
use std::time::Instant;

use holbuild_core::{ChildSpec, Finished, Supervised};

pub(crate) fn run(spec: &ChildSpec, reservation: Option<&File>) -> io::Result<Finished> {
    let start = Instant::now();
    let result = Supervised::spawn_with_reservation(spec, reservation).and_then(Supervised::wait);
    if let Some(mut log) = open_log() {
        let status = if result.as_ref().is_ok_and(|finished| finished.code == 0) {
            "ok"
        } else {
            "fail"
        };
        let program = spec.program.to_string_lossy().replace(['\t', '\n'], " ");
        writeln!(
            log,
            "tool\tkind=run\tstatus={status}\tms={}\targc={}\targv0={program}",
            start.elapsed().as_millis(),
            spec.args.len() + 1,
        )
        .ok();
    }
    result
}

pub(crate) fn phase<T, E>(name: &str, action: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    let time = Phase::start(name);
    let result = action();
    time.finish(if result.is_ok() { "ok" } else { "error" });
    result
}

pub(crate) fn detail<T, E>(name: &str, action: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    if env::var("HOLBUILD_TIMING_DETAIL").as_deref() == Ok("fine") {
        phase(name, action)
    } else {
        action()
    }
}

pub(crate) fn value<T>(name: &str, action: impl FnOnce() -> T) -> T {
    let time = Phase::start(name);
    let result = action();
    time.finish("ok");
    result
}

struct Phase<'a> {
    name: &'a str,
    start: Instant,
}

impl<'a> Phase<'a> {
    fn start(name: &'a str) -> Self {
        Self {
            name,
            start: Instant::now(),
        }
    }

    fn finish(self, status: &str) {
        if let Some(mut log) = open_log() {
            writeln!(
                log,
                "phase\tname={}\tstatus={status}\tms={}",
                self.name,
                self.start.elapsed().as_millis(),
            )
            .ok();
        }
    }
}

fn open_log() -> Option<File> {
    OpenOptions::new()
        .append(true)
        .create(true)
        .open(env::var_os("HOLBUILD_TIMING_LOG")?)
        .ok()
}

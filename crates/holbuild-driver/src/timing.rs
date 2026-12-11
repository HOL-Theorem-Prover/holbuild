use std::env;
use std::fs::OpenOptions;
use std::io::Write as _;
use std::time::Instant;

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
        if let Some(path) = env::var_os("HOLBUILD_TIMING_LOG")
            && let Ok(mut log) = OpenOptions::new().append(true).create(true).open(path)
        {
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

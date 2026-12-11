use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use rustix::fs::{FlockOperation, flock};
use rustix::io::{FdFlags, fcntl_getfd, fcntl_setfd};
use rustix::process::{Pid, Signal, WaitId, WaitIdOptions, kill_process_group, setsid, waitid};

/// The name this binary is re-executed under to supervise one child.
const SUPERVISOR_NAME: &str = "holbuild-supervise";
/// Exit status when the child could not be started.
pub const SETUP_FAILED: i32 = 125;
const KILL_GRACE: Duration = Duration::from_millis(200);
static LAUNCH: Mutex<()> = Mutex::new(());

/// Where a supervised child's output goes.
pub enum ChildOutput {
    Inherit,
    /// Truncated, then receives the child's stdout and stderr.
    File(PathBuf),
    /// The child's stdout is returned in [`Finished::output`].
    Capture,
    /// Captures stdout, writes stderr and records the raw wait status.
    CaptureSeparate {
        stderr: PathBuf,
        wait_status: PathBuf,
    },
}

pub struct ChildSpec {
    pub program: OsString,
    pub args: Vec<OsString>,
    pub env: Vec<(OsString, OsString)>,
    pub dir: PathBuf,
    pub output: ChildOutput,
    /// Written to the child's `oom_score_adj` where the system allows it.
    pub oom_score: Option<i32>,
    /// A file the child runs under an exclusive `flock` of.
    pub mutation_lease: Option<PathBuf>,
}

pub struct Finished {
    /// The child's exit code, 128 plus its signal, or [`SETUP_FAILED`].
    pub code: i32,
    pub signal: Option<i32>,
    pub output: Vec<u8>,
}

pub struct TimedFinished {
    pub result: Finished,
    pub timed_out: bool,
}

/// Stops a supervised child's whole process group. Dropping every
/// canceller of a running child cancels it too.
#[derive(Clone)]
pub struct Canceller(Arc<Mutex<Option<ChildStdin>>>);

impl Canceller {
    pub fn cancel(&self) {
        lock(&self.0).take();
    }
}

/// A child started in its own session under a supervisor process, which
/// stops the child's process group when cancelled or when this process dies.
pub struct Supervised {
    supervisor: Child,
    wait_status: Option<PathBuf>,
    canceller: Canceller,
}

impl Supervised {
    /// # Errors
    /// Fails if this executable cannot be found or the supervisor cannot be spawned.
    pub fn spawn(spec: &ChildSpec) -> io::Result<Self> {
        Self::spawn_with_reservation(spec, None)
    }

    /// The supervisor inherits a locked reservation until the child group exits.
    ///
    /// # Errors
    /// Fails if the supervisor cannot start or the reservation cannot be inherited.
    pub fn spawn_with_reservation(
        spec: &ChildSpec,
        reservation: Option<&File>,
    ) -> io::Result<Self> {
        Self::launch(spec, reservation, true, None)
    }

    /// Starts a child with only the environment in `spec`.
    ///
    /// # Errors
    /// Fails if the supervisor cannot start or the reservation cannot be inherited.
    pub fn spawn_isolated(spec: &ChildSpec, reservation: Option<&File>) -> io::Result<Self> {
        Self::launch(spec, reservation, false, None)
    }

    /// Starts an isolated child and publishes its PID in the observation directory.
    ///
    /// # Errors
    /// As in `spawn_isolated`. The caller owns the observation directory.
    pub fn spawn_observed(spec: &ChildSpec, directory: &Path) -> io::Result<Self> {
        Self::launch(spec, None, false, Some(directory))
    }

    /// The supervisor's PID and, after it has started its child, their session ID.
    #[must_use]
    pub fn pid(&self) -> Pid {
        Pid::from_child(&self.supervisor)
    }

    fn launch(
        spec: &ChildSpec,
        reservation: Option<&File>,
        inherit: bool,
        observe: Option<&Path>,
    ) -> io::Result<Self> {
        let mut command = Command::new(std::env::current_exe()?);
        if !inherit {
            command.env_clear();
        }
        command
            .arg0(SUPERVISOR_NAME)
            .args(supervisor_args(spec, observe))
            .envs(spec.env.iter().map(|(name, value)| (name, value)))
            .stdin(Stdio::piped());
        let mut wait_status = if let ChildOutput::CaptureSeparate { wait_status, .. } = &spec.output
        {
            Some(wait_status.clone())
        } else {
            None
        };
        if matches!(
            spec.output,
            ChildOutput::Capture | ChildOutput::CaptureSeparate { .. }
        ) {
            command.stdout(Stdio::piped());
        }
        if let Some(directory) = observe {
            wait_status = Some(directory.join("wait-status"));
        }
        let mut supervisor = {
            let _launch = lock(&LAUNCH);
            match reservation {
                Some(lease) => spawn_inheriting(&mut command, lease)?,
                None => command.spawn()?,
            }
        };
        let parent = supervisor.stdin.take();
        Ok(Self {
            supervisor,
            wait_status,
            canceller: Canceller(Arc::new(Mutex::new(parent))),
        })
    }

    #[must_use]
    pub fn canceller(&self) -> Canceller {
        self.canceller.clone()
    }

    /// # Errors
    /// Fails if reading the captured output or waiting for the supervisor fails.
    pub fn wait(mut self) -> io::Result<Finished> {
        let mut output = Vec::new();
        if let Some(mut stdout) = self.supervisor.stdout.take() {
            stdout.read_to_end(&mut output)?;
        }
        let supervisor_status = self.supervisor.wait()?;
        let status = self
            .wait_status
            .and_then(|path| std::fs::read(path).ok())
            .and_then(|bytes| <[u8; 4]>::try_from(bytes).ok())
            .map_or(supervisor_status, |bytes| {
                ExitStatus::from_raw(i32::from_ne_bytes(bytes))
            });
        Ok(Finished {
            code: exit_code(status),
            signal: status.signal(),
            output,
        })
    }

    /// Waits until the child finishes or cancels its group at the deadline.
    ///
    /// # Errors
    /// Fails if the supervisor cannot be waited for or its output cannot be read.
    pub fn wait_until(self, deadline: Instant) -> io::Result<TimedFinished> {
        let cancel = self.canceller();
        let (completed, deadline_signal) = mpsc::channel();
        thread::scope(|scope| {
            let timer = scope.spawn(move || {
                let remaining = deadline.saturating_duration_since(Instant::now());
                let timed_out =
                    deadline_signal.recv_timeout(remaining) == Err(RecvTimeoutError::Timeout);
                if timed_out {
                    cancel.cancel();
                }
                timed_out
            });
            let result = self.wait();
            completed.send(()).ok();
            let timed_out = timer
                .join()
                .map_err(|_| io::Error::other("child deadline thread panicked"))?;
            Ok(TimedFinished {
                result: result?,
                timed_out,
            })
        })
    }
}

fn spawn_inheriting(command: &mut Command, lease: &File) -> io::Result<Child> {
    let flags = fcntl_getfd(lease)?;
    fcntl_setfd(lease, flags.difference(FdFlags::CLOEXEC))?;
    let child = command.spawn();
    fcntl_setfd(lease, flags)?;
    child
}

fn supervisor_args(spec: &ChildSpec, observe: Option<&Path>) -> Vec<OsString> {
    let mut args: Vec<OsString> = vec!["--dir".into(), spec.dir.clone().into()];
    match &spec.output {
        ChildOutput::File(log) => args.extend(["--log".into(), log.clone().into()]),
        ChildOutput::Capture => args.push("--capture".into()),
        ChildOutput::CaptureSeparate {
            stderr,
            wait_status,
        } => args.extend([
            "--capture".into(),
            "--stderr".into(),
            stderr.clone().into(),
            "--wait-status".into(),
            wait_status.clone().into(),
        ]),
        ChildOutput::Inherit => (),
    }
    if let Some(score) = spec.oom_score {
        args.extend(["--oom-score".into(), score.to_string().into()]);
    }
    if let Some(lease) = &spec.mutation_lease {
        args.extend(["--lease".into(), lease.clone().into()]);
    }
    if let Some(directory) = observe {
        args.extend(["--observe".into(), directory.as_os_str().to_owned()]);
    }
    args.push("--".into());
    args.push(spec.program.clone());
    args.extend(spec.args.iter().cloned());
    args
}

/// Runs the supervisor and exits if this process was started as one;
/// returns otherwise. Call first in `main`.
pub fn run_supervisor_if_requested() {
    let mut args = std::env::args_os();
    if args.next().is_some_and(|name| name == SUPERVISOR_NAME) {
        let code = SupervisorRequest::parse(args).and_then(SupervisorRequest::run);
        std::process::exit(code.unwrap_or_else(|error| {
            eprintln!("holbuild: cannot start child: {error}");
            SETUP_FAILED
        }));
    }
}

struct SupervisorRequest {
    dir: PathBuf,
    log: Option<PathBuf>,
    capture: bool,
    stderr: Option<PathBuf>,
    wait_status: Option<PathBuf>,
    oom_score: Option<OsString>,
    lease: Option<PathBuf>,
    program: OsString,
    args: Vec<OsString>,
    observe: Option<PathBuf>,
}

impl SupervisorRequest {
    fn parse(mut args: impl Iterator<Item = OsString>) -> io::Result<Self> {
        let (mut dir, mut log, mut oom_score, mut lease) = (None, None, None, None);
        let (mut stderr, mut wait_status, mut observe) = (None, None, None);
        let mut capture = false;
        loop {
            let flag = args.next().ok_or_else(|| invalid("missing --"))?;
            if flag == "--" {
                break;
            }
            if flag == "--capture" {
                capture = true;
                continue;
            }
            let value = args.next().ok_or_else(|| invalid("flag without a value"))?;
            match flag.to_str() {
                Some("--dir") => dir = Some(PathBuf::from(value)),
                Some("--log") => log = Some(PathBuf::from(value)),
                Some("--stderr") => stderr = Some(PathBuf::from(value)),
                Some("--wait-status") => wait_status = Some(PathBuf::from(value)),
                Some("--observe") => observe = Some(PathBuf::from(value)),
                Some("--oom-score") => oom_score = Some(value),
                Some("--lease") => lease = Some(PathBuf::from(value)),
                _ => return Err(invalid("unknown flag")),
            }
        }
        Ok(Self {
            dir: dir.ok_or_else(|| invalid("missing --dir"))?,
            log,
            capture,
            stderr,
            wait_status,
            oom_score,
            lease,
            program: args.next().ok_or_else(|| invalid("missing program"))?,
            args: args.collect(),
            observe,
        })
    }

    fn run(self) -> io::Result<i32> {
        setsid()?;
        if let Some(score) = &self.oom_score {
            std::fs::write("/proc/self/oom_score_adj", score.as_encoded_bytes()).ok();
        }
        let supervision = Arc::new(Supervision::default());
        let watcher = Arc::clone(&supervision);
        thread::spawn(move || {
            io::copy(&mut io::stdin(), &mut io::sink()).ok();
            watcher.cancel();
        });
        let _lease = self.lease.as_deref().map(lock_exclusive).transpose()?;
        let mut child = supervision.start(self.command()?)?;
        if let Some(directory) = &self.observe
            && let Err(error) = std::fs::write(directory.join("child-pid"), child.id().to_string())
        {
            supervision.cancel();
            supervision.finish(child, true)?;
            return Err(error);
        }
        // A descendant can keep stdout open after its leader exits. Keep
        // the leader unreaped and its group cancellable until that pipe ends.
        if let Some(mut output) = child.stdout.take()
            && let Err(error) = io::copy(&mut output, &mut io::stdout().lock())
        {
            supervision.cancel();
            supervision.finish(child, self.observe.is_some())?;
            return Err(error);
        }
        let status = supervision.finish(child, self.observe.is_some())?;
        if let Some(path) = self
            .wait_status
            .or_else(|| self.observe.map(|dir| dir.join("wait-status")))
        {
            std::fs::write(path, status.into_raw().to_ne_bytes())?;
        }
        Ok(exit_code(status))
    }

    fn command(&self) -> io::Result<Command> {
        let mut command = Command::new(&self.program);
        command
            .args(&self.args)
            .current_dir(&self.dir)
            .process_group(0)
            .stdin(Stdio::null());
        if let Some(log) = &self.log {
            let file = File::create(log)?;
            command.stdout(file.try_clone()?).stderr(file);
        } else if self.capture {
            command.stdout(Stdio::piped());
            if let Some(stderr) = &self.stderr {
                command.stderr(File::create(stderr)?);
            }
        }
        Ok(command)
    }
}

#[derive(Default)]
struct Supervision {
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
struct State {
    group: Option<Pid>,
    reaped: bool,
    killing: bool,
}

impl Supervision {
    fn start(&self, mut command: Command) -> io::Result<Child> {
        let mut state = lock(&self.state);
        let child = command.spawn()?;
        state.group = Some(Pid::from_child(&child));
        Ok(child)
    }

    /// Before the child starts, exits; after, signals its group while the
    /// leader is unreaped, so the group id can't have been reused.
    fn cancel(&self) {
        let mut state = lock(&self.state);
        let Some(group) = state.group else {
            std::process::exit(SETUP_FAILED)
        };
        if state.reaped || state.killing {
            return;
        }
        state.killing = true;
        kill_process_group(group, Signal::TERM).ok();
        drop(state);
        thread::sleep(KILL_GRACE);
        let mut state = lock(&self.state);
        kill_process_group(group, Signal::KILL).ok();
        state.killing = false;
        self.changed.notify_all();
    }

    fn finish(&self, mut child: Child, stop_group: bool) -> io::Result<ExitStatus> {
        let pid = Pid::from_child(&child);
        waitid(
            WaitId::Pid(pid),
            WaitIdOptions::EXITED | WaitIdOptions::NOWAIT,
        )?;
        if stop_group {
            self.cancel();
        }
        let mut state = lock(&self.state);
        while state.killing {
            state = self
                .changed
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
        state.reaped = true;
        drop(state);
        child.wait()
    }
}

fn lock_exclusive(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)?;
    flock(&file, FlockOperation::LockExclusive)?;
    Ok(file)
}

fn exit_code(status: ExitStatus) -> i32 {
    status
        .code()
        .or_else(|| status.signal().map(|signal| 128 + signal))
        .unwrap_or(SETUP_FAILED)
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

#[cfg(test)]
mod tests {
    use std::process::{Command, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use super::{Canceller, Supervised};

    #[test]
    fn deadline_cancels_the_parent_pipe() {
        let mut supervisor = Command::new("/bin/sh")
            .args(["-c", "read unused; exit 23"])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let child = Supervised {
            canceller: Canceller(Arc::new(Mutex::new(supervisor.stdin.take()))),
            supervisor,
            wait_status: None,
        };
        let finished = child
            .wait_until(Instant::now() + Duration::from_millis(10))
            .unwrap();
        assert!(finished.timed_out);
        assert_eq!(finished.result.code, 23);
    }
}

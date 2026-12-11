use std::collections::HashSet;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read as _, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use holbuild_core::{
    Admission, HostMemory, MIB, Reservations, STARTUP_SECONDS, memory_admission, remove_if_present,
    write_atomic,
};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;
use rustix::process::{Pid, getsid};
use tempfile::{Builder, NamedTempFile};

use crate::lifecycle::Drain;

const CHARGE: u64 = 3072 * MIB;
const FLOOR: u64 = 2 * CHARGE;
const GIB: u64 = 1024 * MIB;

pub(super) struct Memory {
    directory: Option<PathBuf>,
    charge: u64,
    checks_only: bool,
}

pub(super) struct Reading {
    pub(super) host: HostMemory,
    pub(super) budget: Option<u64>,
    pub(super) charges: Reservations,
    pub(super) leases: u64,
}

pub(super) struct Start<'a> {
    guard: Option<File>,
    directory: Option<&'a Path>,
    pub(super) sample: Option<StartSample>,
    pub(super) refusal: Option<&'static str>,
}

#[derive(Clone, Copy)]
pub(super) struct StartSample {
    pub(super) available: u64,
    pub(super) at: Instant,
}

impl Memory {
    pub(super) fn new(directory: Option<PathBuf>, heap: u64, checks_only: bool) -> Self {
        Self {
            directory,
            charge: heap.saturating_mul(MIB).min(CHARGE),
            checks_only,
        }
    }

    pub(super) fn initialize_budget(&self, margin: u64) -> Result<()> {
        let directory = self
            .directory
            .as_deref()
            .context("--cooperate-dir is required")?;
        let lock = lock_handle(directory)?;
        flock(&lock, FlockOperation::LockExclusive)?;
        let budget = host_memory()?
            .total
            .and_then(|total| total.checked_sub(margin.saturating_mul(GIB)))
            .unwrap_or_default();
        ensure!(budget > 0, "MemTotal must exceed the cooperate margin");
        let value = format!("{budget}\n");
        let path = directory.join("budget");
        if fs::read_to_string(&path).is_ok_and(|prior| value == prior) {
            return Ok(());
        }
        write_atomic(&path, &value)?;
        Ok(())
    }

    pub(super) fn preclaim(&self, drain: &Drain) -> Result<Option<String>> {
        if self.checks_only {
            return Ok(self
                .start(drain)?
                .and_then(|start| start.refusal.map(str::to_owned)));
        }
        let reading = match self.read() {
            Ok(reading) => reading,
            Err(error) if error.downcast_ref::<Errno>() == Some(&Errno::WOULDBLOCK) => {
                return Ok(Some("the memory lease directory is locked".into()));
            }
            Err(error) => return Err(error),
        };
        Ok(self.shortfall(&reading))
    }

    pub(super) fn read(&self) -> Result<Reading> {
        let host = host_memory()?;
        let mut reading = Reading {
            budget: host.default_budget(),
            host,
            charges: Reservations::default(),
            leases: 0,
        };
        let Some(directory) = &self.directory else {
            return Ok(reading);
        };
        let handle = match File::open(directory.join("lock")) {
            Ok(handle) => handle,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(reading),
            Err(error) => return Err(error.into()),
        };
        flock(&handle, FlockOperation::NonBlockingLockExclusive)?;
        match fs::read_to_string(directory.join("budget")) {
            Ok(budget) => reading.budget = Some(budget.trim().parse()?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error.into()),
        }
        for lease in held(directory, "lease-", read_charge)? {
            reading.charges.reserved = reading.charges.reserved.saturating_add(lease.bytes);
            if lease.starting {
                reading.charges.starting = reading.charges.starting.saturating_add(lease.bytes);
            }
            reading.leases += 1;
        }
        Ok(reading)
    }

    pub(super) fn shortfall(&self, read: &Reading) -> Option<String> {
        let budget = read.budget.filter(|_| read.charges.reserved > 0)?;
        match memory_admission(self.charge, budget, &read.host, None, &read.charges) {
            Admission::Start => None,
            Admission::HostWait { available, margin } => Some(format!(
                "MemAvailable {} MiB, less {} MiB for children starting, is below {} MiB plus {} MiB kept free",
                available / MIB,
                read.charges.starting / MIB,
                self.charge / MIB,
                margin / MIB,
            )),
            _ => Some(format!(
                "{} of {} MiB reserved",
                read.charges.reserved / MIB,
                budget / MIB
            )),
        }
    }

    pub(super) fn start(&self, drain: &Drain) -> Result<Option<Start<'_>>> {
        if !self.checks_only {
            return Ok(Some(Start {
                guard: None,
                directory: None,
                sample: sample(host_memory().ok()),
                refusal: None,
            }));
        }
        let directory = self
            .directory
            .as_deref()
            .expect("check worker has a directory");
        let guard = lock_handle(directory)?;
        loop {
            if drain.stopping() {
                return Ok(None);
            }
            match flock(&guard, FlockOperation::NonBlockingLockExclusive) {
                Ok(()) => break,
                Err(Errno::WOULDBLOCK) => drain.pause(Duration::from_millis(100)),
                Err(error) => return Err(error.into()),
            }
        }
        let sample = sample(Some(host_memory()?));
        let refusal = check_refusal(directory, sample)?;
        Ok(Some(Start {
            guard: Some(guard),
            directory: Some(directory),
            sample,
            refusal,
        }))
    }
}

impl Start<'_> {
    pub(super) fn track(self, session: Pid) -> Result<Option<NamedTempFile>> {
        let marker = self
            .directory
            .map(|directory| {
                let mut file = Builder::new()
                    .prefix("pending-start-")
                    .tempfile_in(directory)?;
                flock(file.as_file(), FlockOperation::LockExclusive)?;
                write!(file, "{}", session.as_raw_pid())?;
                file.flush()?;
                Ok::<_, anyhow::Error>(file)
            })
            .transpose()?;
        drop(self.guard);
        Ok(marker)
    }
}

fn host_memory() -> io::Result<HostMemory> {
    let path = env::var_os("HOLBUILD_TEST_MEMINFO")
        .map_or_else(|| PathBuf::from("/proc/meminfo"), PathBuf::from);
    let mut reading = HostMemory::default();
    for line in fs::read_to_string(path)?.lines() {
        let mut columns = line.split_ascii_whitespace();
        let key = columns.next();
        let value = columns.next().and_then(|value| value.parse::<u64>().ok());
        if columns.next() == Some("kB") {
            match key {
                Some("MemTotal:") => reading.total = value.map(|amount| amount * 1024),
                Some("MemAvailable:") => reading.available = value.map(|amount| amount * 1024),
                _ => (),
            }
        }
    }
    Ok(reading)
}

fn sample(host: Option<HostMemory>) -> Option<StartSample> {
    Some(StartSample {
        available: host?.available?,
        at: Instant::now(),
    })
}

fn lock_handle(directory: &Path) -> io::Result<File> {
    fs::create_dir_all(directory)?;
    let path = directory.join("lock");
    File::open(&path).or_else(|error| {
        if error.kind() != io::ErrorKind::NotFound {
            return Err(error);
        }
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => File::open(&path),
            result => result,
        }
    })
}

struct Charge {
    bytes: u64,
    session: Option<Pid>,
    starting: bool,
}

fn read_charge(path: &Path, mut file: &File) -> Result<Charge> {
    let mut text = String::new();
    file.read_to_string(&mut text)?;
    let pid = path
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.split('-').nth(1))
        .and_then(|pid| i32::from_str_radix(pid, 16).ok())
        .and_then(Pid::from_raw);
    let session = pid.and_then(|pid| getsid(Some(pid)).ok());
    let age = file.metadata()?.modified()?.elapsed().unwrap_or_default();
    Ok(Charge {
        bytes: text.trim().parse()?,
        session,
        starting: age < Duration::from_secs(STARTUP_SECONDS),
    })
}

fn starting_bytes(directory: &Path) -> Result<u64> {
    let leases = held(directory, "lease-", read_charge)?;
    let sessions: HashSet<_> = leases.iter().filter_map(|lease| lease.session).collect();
    let pending = held(directory, "pending-start-", |path, mut file| {
        let mut text = String::new();
        file.read_to_string(&mut text)?;
        if Pid::from_raw(text.trim().parse::<i32>()?).is_some_and(|id| sessions.contains(&id)) {
            remove_if_present(path)?;
            return Ok(0);
        }
        Ok(CHARGE)
    })?;
    Ok(leases
        .iter()
        .filter(|lease| lease.starting)
        .map(|lease| lease.bytes)
        .chain(pending)
        .fold(0, u64::saturating_add))
}

fn held<T>(
    directory: &Path,
    prefix: &str,
    read: impl Fn(&Path, &File) -> Result<T>,
) -> Result<Vec<T>> {
    let mut charges = Vec::new();
    for item in fs::read_dir(directory)? {
        let item = item?;
        if !item
            .file_name()
            .as_encoded_bytes()
            .starts_with(prefix.as_bytes())
        {
            continue;
        }
        let Ok(file) = File::open(item.path()) else {
            continue;
        };
        match flock(&file, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => (),
            Err(Errno::WOULDBLOCK) => charges.push(read(&item.path(), &file)?),
            Err(error) => return Err(error.into()),
        }
    }
    Ok(charges)
}

fn check_refusal(directory: &Path, sample: Option<StartSample>) -> Result<Option<&'static str>> {
    let starting = starting_bytes(directory)?;
    Ok(match sample.map(|item| item.available) {
        None => Some("no_evidence"),
        Some(available) if available < FLOOR => Some("under_floor"),
        Some(available) if available.saturating_sub(starting) < FLOOR => Some("starting_charges"),
        Some(_) => None,
    })
}

#[cfg(test)]
mod tests {
    use super::{GIB, Instant, Start, StartSample, check_refusal};

    #[test]
    fn pending_check_start_counts_against_the_next_worker() {
        let directory = tempfile::tempdir().unwrap();
        let sample = Some(StartSample {
            available: 8 * GIB,
            at: Instant::now(),
        });
        let first = Start {
            guard: None,
            directory: Some(directory.path()),
            sample,
            refusal: check_refusal(directory.path(), sample).unwrap(),
        };
        assert_eq!(first.refusal, None);
        let pending = first.track(rustix::process::getpid()).unwrap();
        assert_eq!(
            check_refusal(directory.path(), sample).unwrap(),
            Some("starting_charges")
        );
        drop(pending);
        assert_eq!(check_refusal(directory.path(), sample).unwrap(), None);
    }
}

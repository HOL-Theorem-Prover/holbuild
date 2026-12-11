use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use holbuild_core::{MIB, WorkerHost};
use rustix::fs::statvfs;

use super::admission::Memory;
use super::config::{Config, boot_id};

const FLOOR: u64 = 4 * (1 << 30);

pub(super) struct Disk {
    cache: PathBuf,
    temporary: PathBuf,
}

impl Disk {
    pub(super) fn new(cache: PathBuf) -> Self {
        Self {
            cache,
            temporary: std::env::temp_dir(),
        }
    }

    pub(super) fn shortfall(&self) -> Result<Option<String>> {
        for path in [&self.cache, &self.temporary] {
            let free = free_bytes(path)?;
            if free < FLOOR {
                return Ok(Some(format!(
                    "{} has {} MiB free, below {} MiB",
                    path.display(),
                    free / MIB,
                    FLOOR / MIB
                )));
            }
        }
        Ok(None)
    }

    fn free(&self) -> Result<u64> {
        Ok(free_bytes(&self.cache)?.min(free_bytes(&self.temporary)?))
    }

    pub(super) fn clear_scratch(&self) -> Result<()> {
        for item in fs::read_dir(&self.cache)? {
            let item = item?;
            if item
                .file_name()
                .as_encoded_bytes()
                .starts_with(b"module-writer-")
            {
                remove(&item.path())?;
            }
        }
        for name in ["action-resident", "parked-records", "parked-stats"] {
            remove(&self.cache.join(name))?;
        }
        for name in ["action", "action-scratch", "parked", "action-parked", "tmp"] {
            match fs::read_dir(self.cache.join(name)) {
                Ok(items) => {
                    for item in items {
                        remove(&item?.path())?;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }
}

fn free_bytes(path: &Path) -> Result<u64> {
    let stats =
        statvfs(path).with_context(|| format!("reading free space at {}", path.display()))?;
    Ok(stats.f_bavail.saturating_mul(stats.f_frsize))
}

fn remove(path: &Path) -> io::Result<()> {
    let result = if path.symlink_metadata().is_ok_and(|meta| meta.is_dir()) {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    };
    match result {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

pub(super) struct Host {
    id: Option<String>,
    rank: u16,
    check: bool,
    memory: Arc<Memory>,
    disk: Arc<Disk>,
    cpu: Mutex<Option<Cpu>>,
}

impl Host {
    pub(super) fn new(config: &Config, memory: Arc<Memory>, disk: Arc<Disk>) -> Self {
        Self {
            id: boot_id()
                .map_err(|error| eprintln!("reading host boot id: {error}"))
                .ok(),
            rank: config.rank,
            check: config.checks_only,
            memory,
            disk,
            cpu: Mutex::default(),
        }
    }

    pub(super) fn report(&self) -> Option<WorkerHost> {
        let mut record = WorkerHost {
            id: self.id.clone()?,
            rank: self.rank,
            ..WorkerHost::default()
        };
        if !self.check
            && let Ok(memory) = self.memory.read()
            && let Ok(disk) = self.disk.free()
        {
            record.cpu_idle_pct = self.cpu_idle();
            record.mem_total = memory.host.total;
            record.mem_available = memory.host.available;
            record.budget = memory.budget;
            record.reserved = Some(memory.charges.reserved);
            record.leases = Some(memory.leases);
            record.memory_short = Some(self.memory.shortfall(&memory).is_some());
            record.disk_free = Some(disk);
        }
        Some(record)
    }

    fn cpu_idle(&self) -> Option<f64> {
        let mut previous = self.cpu.lock().expect("CPU sample");
        if previous
            .as_ref()
            .is_some_and(|sample| sample.at.elapsed() < Duration::from_secs(1))
        {
            return None;
        }
        let current = Cpu::read()?;
        let percent = previous
            .as_ref()
            .and_then(|sample| current.idle_pct(sample));
        *previous = Some(current);
        percent
    }
}

struct Cpu {
    at: Instant,
    idle: u64,
    total: u64,
}

impl Cpu {
    fn read() -> Option<Self> {
        let stat = fs::read_to_string("/proc/stat").ok()?;
        let line = stat.lines().next()?.strip_prefix("cpu ")?;
        let ticks = line
            .split_ascii_whitespace()
            .take(8)
            .map(str::parse)
            .collect::<Result<Vec<u64>, _>>()
            .ok()?;
        Some(Self {
            at: Instant::now(),
            idle: *ticks.get(3)?,
            total: ticks.iter().sum(),
        })
    }

    fn idle_pct(&self, previous: &Self) -> Option<f64> {
        let total = self.total.checked_sub(previous.total)?;
        let idle = self.idle.checked_sub(previous.idle)?;
        if total == 0 || total < idle {
            return None;
        }
        let tenths = u16::try_from((idle * 1000 + total / 2) / total).ok()?;
        Some(f64::from(tenths) / 10.0)
    }
}

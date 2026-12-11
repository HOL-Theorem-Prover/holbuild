use std::env;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Read as _, Write as _};
use std::num::NonZeroU32;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result, anyhow, bail};
use holbuild_core::{
    Admission, CgroupMemory, HostMemory, MIB, Reservations, STARTUP_SECONDS, memory_admission,
};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;

#[derive(Clone)]
pub(crate) struct Cooperation {
    dir: PathBuf,
    budget: Option<u64>,
    charge: u64,
}

impl Cooperation {
    pub(crate) fn configure(
        dir: Option<PathBuf>,
        budget: Option<NonZeroU32>,
        charge: Option<NonZeroU32>,
        max_heap: Option<NonZeroU32>,
    ) -> Result<Option<Self>> {
        let dir = dir.or_else(|| {
            env::var_os("HOLBUILD_COOPERATE_DIR")
                .filter(|dir| !dir.is_empty())
                .map(PathBuf::from)
        });
        let Some(dir) = dir else {
            if budget.is_some() {
                bail!("--machine-max-mem requires --cooperate-dir DIR");
            }
            if charge.is_some() {
                bail!("--child-charge requires --cooperate-dir DIR");
            }
            return Ok(None);
        };
        if dir.as_os_str().is_empty() {
            bail!("--cooperate-dir requires DIR");
        }
        let mib = |value: NonZeroU32| u64::from(value.get());
        let charge = charge.map(mib).or_else(|| host_memory().default_charge(max_heap.map(mib)))
            .ok_or_else(|| anyhow!("--cooperate-dir requires --max-heap MB or --child-charge MB where MemAvailable cannot be read"))?;
        Ok(Some(Self {
            dir: std::path::absolute(dir)?,
            budget: budget.map(|megabytes| mib(megabytes) * MIB),
            charge: charge * MIB,
        }))
    }

    pub(crate) fn reserve_until(
        &self,
        stopped: impl Fn() -> bool,
        report: impl FnOnce(&str) -> io::Result<()>,
    ) -> Result<File> {
        fs::create_dir_all(&self.dir)?;
        let mut report = Some(report);
        loop {
            check_running(&stopped)?;
            let why = match self.try_reserve(&stopped)? {
                Reservation::Acquired(file) => {
                    check_running(&stopped)?;
                    return Ok(file);
                }
                Reservation::Wait(why) => why,
            };
            if let Some(report) = report.take() {
                report(&format!(
                    "needs {}, {why}",
                    mib_text(i128::from(self.charge))
                ))?;
            }
            let jitter = SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .unwrap_or_default()
                .subsec_millis()
                % 250;
            thread::sleep(Duration::from_millis(500 + u64::from(jitter)));
        }
    }

    fn try_reserve(&self, stopped: impl Fn() -> bool) -> Result<Reservation> {
        let _lock = lock(&self.dir.join("lock"), stopped)?;
        let host = host_memory();
        let budget = self.current_budget(&host)?;
        let leases = scan_leases(&self.dir)?;
        let decision = memory_admission(self.charge, budget, &host, cgroup_memory(), &leases);
        self.resolve(decision, budget, &leases)
    }

    fn resolve(
        &self,
        admission: Admission,
        budget: u64,
        leases: &Reservations,
    ) -> Result<Reservation> {
        let dir = self.dir.display();
        let charge = mib_text(i128::from(self.charge));
        let budget = mib_text(i128::from(budget));
        let starting = if leases.starting > 0 {
            format!(
                " less {} for children starting",
                mib_text(i128::from(leases.starting))
            )
        } else {
            String::new()
        };
        let why = match admission {
            Admission::Start => return Ok(Reservation::Acquired(self.create_lease()?)),
            Admission::OverBudget => bail!(
                "a child's reservation of {charge} (--child-charge or its default) exceeds the machine budget of {budget} in {dir}"
            ),
            Admission::OverCgroup(limit) => bail!(
                "a child's reservation of {charge} (--child-charge or its default) exceeds the cgroup memory limit of {} for {dir}",
                mib_text(i128::from(limit))
            ),
            Admission::BudgetWait => format!(
                "{} of {budget} reserved in {dir}",
                mib_text(i128::from(leases.reserved))
            ),
            Admission::CgroupWait(headroom) => format!(
                "cgroup memory headroom is {}{starting}, below the charge",
                mib_text(headroom)
            ),
            Admission::HostWait { available, margin } => format!(
                "MemAvailable is {}{starting}, below the charge plus {} kept free",
                mib_text(i128::from(available)),
                mib_text(i128::from(margin))
            ),
        };
        Ok(Reservation::Wait(why))
    }

    fn create_lease(&self) -> Result<File> {
        let mut lease = tempfile::Builder::new()
            .prefix("lease-")
            .tempfile_in(&self.dir)?;
        lease
            .as_file()
            .set_permissions(Permissions::from_mode(0o644))?;
        writeln!(lease, "{}", self.charge)?;
        if !try_lock(lease.as_file())? {
            bail!("could not lock new lease {}", lease.path().display());
        }
        let (file, _) = lease.keep()?;
        Ok(file)
    }

    fn current_budget(&self, host: &HostMemory) -> Result<u64> {
        let path = self.dir.join("budget");
        match File::open(&path) {
            Ok(file) => {
                let current = read_number(file, &path)?;
                if let Some(wanted) = self.budget
                    && current != wanted
                {
                    bail!(
                        "--machine-max-mem {} ({wanted} bytes) conflicts with {current} bytes in {}",
                        wanted / MIB,
                        path.display()
                    );
                }
                Ok(current)
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                if let Some(budget) = self.budget {
                    write_shared(&path, format!("{budget}\n").as_bytes())?;
                    return Ok(budget);
                }
                let dir = self.dir.display();
                match host.default_budget() {
                    Some(0) => bail!(
                        "machine memory is too small for a default budget in {dir}; pass --machine-max-mem MB"
                    ),
                    Some(budget) => Ok(budget),
                    None => bail!(
                        "cannot read MemTotal from /proc/meminfo for a default budget in {dir}; pass --machine-max-mem MB"
                    ),
                }
            }
            Err(error) => Err(error).with_context(|| path.display().to_string()),
        }
    }
}

enum Reservation {
    Acquired(File),
    Wait(String),
}

fn host_memory() -> HostMemory {
    let path = env::var_os("HOLBUILD_TEST_MEMINFO")
        .map_or_else(|| PathBuf::from("/proc/meminfo"), PathBuf::from);
    let mut memory = HostMemory::default();
    let Ok(data) = fs::read_to_string(path) else {
        return memory;
    };
    for line in data.lines() {
        let fields = line.split_whitespace().collect::<Vec<_>>();
        let [label, value, "kB"] = fields.as_slice() else {
            continue;
        };
        let bytes = value
            .parse::<u64>()
            .ok()
            .and_then(|kb| kb.checked_mul(1024));
        match *label {
            "MemTotal:" => memory.total = bytes,
            "MemAvailable:" => memory.available = bytes,
            _ => (),
        }
    }
    memory
}

fn cgroup_dir() -> Option<PathBuf> {
    match env::var_os("HOLBUILD_TEST_CGROUP") {
        Some(dir) if dir.is_empty() => None,
        Some(dir) => Some(PathBuf::from(dir)),
        None => {
            let data = fs::read_to_string("/proc/self/cgroup").ok()?;
            let group = data.lines().find_map(|line| line.strip_prefix("0::"))?;
            Some(Path::new("/sys/fs/cgroup").join(group.trim_start_matches('/')))
        }
    }
}

fn cgroup_memory() -> Option<CgroupMemory> {
    cgroup_dir()?
        .ancestors()
        .filter_map(read_cgroup)
        .reduce(|a, b| CgroupMemory {
            headroom: a.headroom.min(b.headroom),
            limit: a.limit.min(b.limit),
        })
}

pub(crate) struct MemoryEvents(Vec<MemoryEventFile>);

struct MemoryEventFile {
    path: PathBuf,
    oom: Option<u64>,
    oom_kill: Option<u64>,
}

impl MemoryEvents {
    pub(crate) fn read() -> Self {
        Self(
            cgroup_dir()
                .into_iter()
                .flat_map(|dir| {
                    dir.ancestors()
                        .filter_map(MemoryEventFile::read)
                        .collect::<Vec<_>>()
                })
                .collect(),
        )
    }

    pub(crate) fn change(&self, after: &Self) -> String {
        if self.0.is_empty() {
            return "cgroup memory.events unavailable".to_owned();
        }
        let mut lines = vec!["shared cgroup pressure (not victim attribution):".to_owned()];
        for prior in &self.0 {
            let recent = after.0.iter().find(|file| file.path == prior.path);
            let oom = recent.and_then(|file| file.oom);
            let oom_kill = recent.and_then(|file| file.oom_kill);
            let counters = [
                ("oom", prior.oom, oom),
                ("oom_kill", prior.oom_kill, oom_kill),
            ]
            .into_iter()
            .filter_map(|(name, prior, recent)| Some(counter_change(name, prior?, recent)))
            .collect::<Vec<_>>();
            lines.push(format!("{}: {}", prior.path.display(), counters.join(", ")));
        }
        lines.join("\n")
    }
}

impl MemoryEventFile {
    fn read(group: &Path) -> Option<Self> {
        let path = group.join("memory.events");
        let text = fs::read_to_string(&path).ok()?;
        let mut file = Self {
            path,
            oom: None,
            oom_kill: None,
        };
        for line in text.lines() {
            let mut fields = line.split_whitespace();
            let (Some(name), Some(number), None) = (fields.next(), fields.next(), fields.next())
            else {
                continue;
            };
            if !number.bytes().all(|byte| byte.is_ascii_digit()) {
                continue;
            }
            match name {
                "oom" => file.oom = number.parse().ok(),
                "oom_kill" => file.oom_kill = number.parse().ok(),
                _ => (),
            }
        }
        (file.oom.is_some() || file.oom_kill.is_some()).then_some(file)
    }
}

fn counter_change(name: &str, prior: u64, recent: Option<u64>) -> String {
    recent.map_or_else(
        || format!("{name}={prior}->unavailable (delta unknown)"),
        |recent| {
            let delta = i128::from(recent) - i128::from(prior);
            format!("{name}={prior}->{recent} (delta {delta})")
        },
    )
}

fn read_cgroup(dir: &Path) -> Option<CgroupMemory> {
    let limit = fs::read_to_string(dir.join("memory.max"))
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()?;
    let current = fs::read_to_string(dir.join("memory.current"))
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()?;
    let stats = fs::read_to_string(dir.join("memory.stat")).unwrap_or_default();
    let inactive = stats
        .lines()
        .find_map(|line| line.strip_prefix("inactive_file "))
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or_default();
    Some(CgroupMemory {
        limit,
        headroom: i128::from(limit) - i128::from(current) + i128::from(inactive),
    })
}

fn check_running(stopped: impl Fn() -> bool) -> Result<()> {
    if stopped() {
        bail!("build stopped while waiting for machine memory");
    }
    Ok(())
}

fn lock(path: &Path, stopped: impl Fn() -> bool) -> Result<File> {
    let timeout = lock_timeout()?;
    let file = match File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            match write_shared(path, b"") {
                Ok(()) => (),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
                Err(error) => return Err(error.into()),
            }
            File::open(path)?
        }
        Err(error) => return Err(error.into()),
    };
    let started = Instant::now();
    let mut next_report = 30;
    while !try_lock(&file)? {
        check_running(&stopped)?;
        let seconds = started.elapsed().as_secs();
        if timeout > 0 && seconds >= timeout {
            bail!(
                "could not lock {} for {timeout}s: another process holds it",
                path.display()
            );
        }
        if seconds >= next_report {
            eprintln!(
                "holbuild: waiting {seconds}s for machine-memory lock {}",
                path.display()
            );
            next_report = seconds + 30;
        }
        thread::sleep(Duration::from_millis(20));
    }
    Ok(file)
}

fn lock_timeout() -> Result<u64> {
    let Ok(text) = env::var("HOLBUILD_COOPERATE_LOCK_TIMEOUT") else {
        return Ok(600);
    };
    if text.is_empty() || text.len() > 9 || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        bail!(
            "HOLBUILD_COOPERATE_LOCK_TIMEOUT must be a whole number of seconds (0 for no limit), got {}",
            shell_quote(&text)
        );
    }
    Ok(text.parse()?)
}

fn scan_leases(dir: &Path) -> Result<Reservations> {
    let mut leases = Reservations::default();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if !entry.file_name().as_encoded_bytes().starts_with(b"lease-") {
            continue;
        }
        let path = entry.path();
        let file = match File::open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error).with_context(|| path.display().to_string()),
        };
        if try_lock(&file)? {
            fs::remove_file(path).ok();
        } else {
            let modified = file.metadata()?.modified()?;
            let bytes = read_number(file, &path)?;
            leases.reserved += bytes;
            if modified.elapsed().unwrap_or_default() < Duration::from_secs(STARTUP_SECONDS) {
                leases.starting += bytes;
            }
        }
    }
    Ok(leases)
}

fn read_number(file: File, path: &Path) -> Result<u64> {
    let mut data = String::new();
    file.take(64).read_to_string(&mut data)?;
    let value = data.trim();
    if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_digit()) {
        bail!(
            "{}: expected a decimal byte count, got {}",
            path.display(),
            shell_quote(&data)
        );
    }
    Ok(value.parse()?)
}

fn try_lock(file: &File) -> io::Result<bool> {
    match flock(file, FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Ok(true),
        Err(Errno::AGAIN | Errno::INTR) => Ok(false),
        Err(error) => Err(error.into()),
    }
}

fn write_shared(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.set_permissions(Permissions::from_mode(0o644))?;
    file.write_all(bytes)
}

fn mib_text(bytes: i128) -> String {
    format!("{} MiB", bytes.div_euclid(i128::from(MIB)))
}

fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

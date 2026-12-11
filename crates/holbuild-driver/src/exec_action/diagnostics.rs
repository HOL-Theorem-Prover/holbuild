use std::env;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use holbuild_core::ActionFailure;

const NO_SPACE: &[u8] = b"No space left on device";
const NO_STORE: &[u8] = b"Run out of store";
const DROPPING_CHECKPOINT: &[u8] = b"holbuild: warning: dropping checkpoint";
const KEEP: usize = DROPPING_CHECKPOINT.len();

pub(super) fn oom_kills() -> Option<u64> {
    let path = env::var_os("HOLBUILD_TEST_MEMORY_EVENTS")
        .map(PathBuf::from)
        .or_else(|| {
            let membership = fs::read_to_string("/proc/self/cgroup").ok()?;
            let cgroup = membership
                .lines()
                .find_map(|line| line.strip_prefix("0::/"))?;
            Some(
                Path::new("/sys/fs/cgroup")
                    .join(cgroup)
                    .join("memory.events"),
            )
        })?;
    let events = fs::read_to_string(path).ok()?;
    let mut counts = events
        .lines()
        .filter_map(|line| line.strip_prefix("oom_kill ")?.trim().parse::<u64>().ok());
    counts.next().filter(|_| counts.next().is_none())
}

#[derive(Clone, Copy, Default)]
struct LogEvidence {
    out_of_store: bool,
    out_of_space: bool,
}

impl LogEvidence {
    fn read(path: &Path) -> std::io::Result<Self> {
        let mut reader = BufReader::with_capacity(65_536, File::open(path)?);
        let mut evidence = Self::default();
        let mut line = Vec::new();
        let mut start = true;
        let mut checkpoint_warning = false;
        loop {
            let chunk = reader.fill_buf()?;
            if chunk.is_empty() {
                return Ok(evidence);
            }
            let bytes = chunk.len();
            for segment in chunk.split_inclusive(|&byte| byte == b'\n') {
                line.extend_from_slice(segment);
                let complete = segment.ends_with(b"\n");
                if !complete && start && line.len() < KEEP {
                    continue;
                }
                checkpoint_warning |= start && line.starts_with(DROPPING_CHECKPOINT);
                evidence.out_of_store |= contains(&line, NO_STORE);
                evidence.out_of_space |= !checkpoint_warning && contains(&line, NO_SPACE);
                if complete {
                    line.clear();
                    start = true;
                    checkpoint_warning = false;
                } else {
                    let cut = line.len().saturating_sub(KEEP);
                    line.drain(..cut);
                    start = false;
                }
            }
            reader.consume(bytes);
        }
    }
}

fn below_disk_floor(path: &Path) -> bool {
    let (bytes, inodes) = env::var("HOLBUILD_TEST_DISK_FLOOR")
        .ok()
        .and_then(|floor| {
            let mut fields = floor.split_ascii_whitespace();
            let bytes = fields.next()?.parse::<u64>().ok()?;
            let inodes = fields.next()?.parse::<u64>().ok()?;
            fields.next().is_none().then_some((bytes, inodes))
        })
        .unwrap_or((4 << 30, 1024));
    rustix::fs::statvfs(path).is_ok_and(|stat| {
        stat.f_bavail.saturating_mul(stat.f_frsize) < bytes
            || (stat.f_files != 0 && stat.f_favail < inodes)
    })
}

fn contains(text: &[u8], needle: &[u8]) -> bool {
    text.windows(needle.len()).any(|part| part == needle)
}

pub(super) struct Diagnostic {
    pub(super) kind: ActionFailure,
    pub(super) message: String,
    pub(super) memory_cause: Option<&'static str>,
}

impl Diagnostic {
    pub(super) fn from_failure(
        default: ActionFailure,
        message: String,
        log: &Path,
        before: Option<u64>,
        child_failed: bool,
    ) -> Self {
        let mut evidence = LogEvidence::read(log).unwrap_or_default();
        if child_failed {
            let stage = log.parent().expect("an action log has a parent");
            evidence.out_of_space |= below_disk_floor(stage);
        } else {
            evidence.out_of_space |= contains(message.as_bytes(), NO_SPACE);
        }
        let after = child_failed.then(oom_kills).flatten();
        Self::classify(default, message, evidence, before, after)
    }

    pub(super) fn append_children_peak(&mut self) {
        use nix::sys::resource::{UsageWho, getrusage};
        let Ok(usage) = getrusage(UsageWho::RUSAGE_CHILDREN) else {
            return;
        };
        let units_per_mb = if cfg!(target_vendor = "apple") {
            1 << 20
        } else {
            1 << 10
        };
        let peak = usage.max_rss() / units_per_mb;
        if peak > 0 {
            use std::fmt::Write as _;
            write!(
                self.message,
                "\nlargest child resident set so far: {peak} MB"
            )
            .expect("writes to String succeed");
        }
    }

    fn classify(
        default: ActionFailure,
        mut message: String,
        evidence: LogEvidence,
        before: Option<u64>,
        after: Option<u64>,
    ) -> Self {
        let killed = before.zip(after).filter(|(old, new)| old < new);
        let memory_cause = match (killed, evidence.out_of_store) {
            (Some(_), true) => Some("both"),
            (Some(_), false) => Some("kernel-oom"),
            (None, true) => Some("poly-out-of-store"),
            (None, false) => None,
        };
        if let Some((before, after)) = killed {
            use std::fmt::Write as _;
            write!(message, "\nthe kernel's OOM killer killed a process of the action (cgroup oom_kill count {before} -> {after})")
                .expect("writes to String succeed");
        }
        let kind = if default == ActionFailure::TacticTimeout
            && (memory_cause.is_some() || !evidence.out_of_space)
        {
            default
        } else if memory_cause.is_some() {
            ActionFailure::Memory
        } else if evidence.out_of_space {
            ActionFailure::Disk
        } else {
            default
        };
        Self {
            kind,
            message,
            memory_cause,
        }
    }
}

pub(super) fn lost_restored_file(
    root: &Path,
    diagnostic: &str,
    log: &Path,
    restored: impl Fn(&Path) -> bool,
) -> bool {
    let lost = |line: &str| {
        ["Cannot find file ", "Use: non-existent file "]
            .iter()
            .flat_map(|prefix| {
                line.match_indices(prefix)
                    .map(move |(at, _)| &line[at + prefix.len()..])
            })
            .filter_map(|path| path.split_ascii_whitespace().next())
            .map(|path| Path::new(path.trim_end_matches(['"', '\'', ':'])))
            .any(|path| path.starts_with(root) && restored(path))
    };
    diagnostic.lines().any(lost)
        || File::open(log).is_ok_and(|file| {
            BufReader::new(file)
                .lines()
                .map_while(Result::ok)
                .any(|line| lost(&line))
        })
}

pub(super) fn child_failure(code: i32, log: &Path) -> (ActionFailure, String) {
    if let Some(signal) = code.checked_sub(128).filter(|&signal| signal > 0) {
        let name = match signal {
            2 => " (SIGINT)",
            6 => " (SIGABRT)",
            7 => " (SIGBUS)",
            9 => " (SIGKILL)",
            11 => " (SIGSEGV)",
            15 => " (SIGTERM)",
            _ => "",
        };
        return (
            ActionFailure::Internal,
            format!("the script failed\nHOL was killed by signal {signal}{name}"),
        );
    }
    let mut message = "the script failed".to_owned();
    if fs::metadata(log).is_ok_and(|info| info.len() == 0) {
        use std::fmt::Write as _;
        write!(message, "\nHOL exited without output (exit status {code})")
            .expect("writes to String succeed");
    }
    (ActionFailure::Script, message)
}

#[cfg(test)]
mod tests {
    use super::{ActionFailure, Diagnostic, LogEvidence};

    #[test]
    fn tactic_timeout_precedes_memory_evidence_and_disk_errors_keep_their_kind() {
        for (before, store, disk, expected) in [
            (0, false, false, ActionFailure::TacticTimeout),
            (1, true, false, ActionFailure::TacticTimeout),
            (0, true, false, ActionFailure::TacticTimeout),
            (1, false, false, ActionFailure::TacticTimeout),
            (1, false, true, ActionFailure::Disk),
        ] {
            let evidence = LogEvidence {
                out_of_store: store,
                out_of_space: disk,
            };
            let diagnostic = Diagnostic::classify(
                ActionFailure::TacticTimeout,
                "tactic timed out after 2.5s while building ATheory: slow_tac".to_owned(),
                evidence,
                Some(before),
                Some(1),
            );
            assert_eq!(diagnostic.kind, expected);
            assert!(diagnostic.message.starts_with("tactic timed out"));
            assert_eq!(diagnostic.message.contains("OOM killer"), before == 0);
        }
    }
}

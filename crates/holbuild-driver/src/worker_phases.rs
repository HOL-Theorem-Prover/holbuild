use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufRead, BufReader, Read as _};
use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const MARKS: [&str; 6] = [
    "holloadend",
    "holscriptstart",
    "holscriptend",
    "holexportend",
    "holpartend",
    "holexitmark",
];
const COUNTS: &[&str] = &[
    "holsalvage",
    "holleaves",
    "holrewind",
    "holtactics",
    "holprint",
    "holsave",
    "holgap",
    "holplan",
    "holreplay",
    "holresume",
    "holcompiledn",
    "holreplayedn",
    "holrewoundn",
    "holmodhitn",
    "holmodmissn",
    "holmodwriten",
    "srclib",
    "srclibn",
    "srcrt",
    "srcrtn",
    "srcthy",
    "srcthyn",
];

#[derive(Default)]
pub(crate) struct WorkerPhases(Mutex<Timing>);

#[derive(Default)]
struct Timing {
    children_ms: u64,
    admit: Option<Duration>,
    analyse: Option<Duration>,
    analyser: Option<Duration>,
    values: BTreeMap<&'static str, u64>,
}

#[derive(Default)]
struct ChildLog {
    script_start: Option<u64>,
    script_end: Option<u64>,
    export_end: Option<u64>,
    first_load_end: Option<u64>,
    preload_saves: u64,
    runtimes: Vec<Runtime>,
    counts: BTreeMap<&'static str, u64>,
}

struct Runtime {
    load: u64,
    part_end: u64,
    exit: u64,
}

impl WorkerPhases {
    pub(crate) fn admitted(&self, duration: Duration) {
        let mut phases = self.0.lock().expect("worker timings");
        *phases.admit.get_or_insert(Duration::ZERO) += duration;
    }

    pub(crate) fn child(&self, log: &Path, started: SystemTime) {
        let ended = SystemTime::now();
        let mut phases = self.0.lock().expect("worker timings");
        phases.children_ms += millis(ended.duration_since(started).unwrap_or_default());
        if let Ok(file) = File::open(log) {
            ChildLog::read(BufReader::new(file)).record(started, ended, &mut phases.values);
        }
    }

    pub(crate) fn analysed(&self, duration: Duration) {
        let mut phases = self.0.lock().expect("worker timings");
        *phases.analyse.get_or_insert(Duration::ZERO) += duration;
    }

    pub(crate) fn ran_analyser(&self, duration: Duration) {
        let mut phases = self.0.lock().expect("worker timings");
        *phases.analyser.get_or_insert(Duration::ZERO) += duration;
    }

    pub(crate) fn record(&self, hol_ms: u64, result: &mut BTreeMap<String, u64>) {
        let phases = self.0.lock().expect("worker timings");
        result.extend(
            phases
                .values
                .iter()
                .map(|(name, value)| ((*name).to_owned(), *value)),
        );
        for (name, time) in [
            ("holadmit", phases.admit),
            ("analyse", phases.analyse),
            ("analyserun", phases.analyser),
        ] {
            if let Some(time) = time {
                result.insert(name.to_owned(), millis(time));
            }
        }
        if phases.children_ms != 0 {
            result.insert(
                "holdriver".to_owned(),
                hol_ms
                    .saturating_sub(phases.children_ms)
                    .saturating_sub(phases.admit.map_or(0, millis)),
            );
        }
    }
}

impl ChildLog {
    fn read(mut log: impl BufRead) -> Self {
        const LIMIT: u64 = 4097;
        let mut phases = Self::default();
        let mut line = Vec::new();
        loop {
            line.clear();
            let Ok(length) = (&mut log).take(LIMIT).read_until(b'\n', &mut line) else {
                break;
            };
            if length == 0 || line.starts_with(b"holbuild: exec-action failed:") {
                break;
            }
            if length == 4097 && !line.ends_with(b"\n") {
                if log.skip_until(b'\n').is_err() {
                    break;
                }
                continue;
            }
            if let Ok(line) = std::str::from_utf8(&line) {
                phases.line(line.trim_end());
            }
        }
        phases
    }

    fn line(&mut self, line: &str) {
        if line.starts_with("theory modules: ")
            && line.ends_with(": module refused, loading from .dat")
        {
            add(&mut self.counts, "holmodrefusedn", 1);
        }
        let Some(fields) = line.strip_prefix("holbuild hol-phases ") else {
            return;
        };
        if fields.ends_with(" failure-ready=1") {
            return;
        }
        let mut marks = [None; MARKS.len()];
        let mut saved = 0u64;
        for (name, value) in fields
            .split_ascii_whitespace()
            .filter_map(|field| field.split_once('='))
        {
            let Ok(value) = value.parse::<u64>() else {
                continue;
            };
            if let Some(index) = MARKS.iter().position(|mark| *mark == name) {
                marks[index] = Some(value);
            } else if let Some(name) = COUNTS.iter().find(|count| **count == name) {
                add(&mut self.counts, name, value);
                if *name == "holsave" {
                    saved = saved.saturating_add(value);
                }
            }
        }
        let [load, start, end, export, part_end, exit] = marks;
        self.script_start = self.script_start.or(start);
        self.script_end = self.script_end.or(end);
        self.export_end = self.export_end.or(export);
        if let Some(load) = load {
            self.first_load_end = Some(self.first_load_end.map_or(load, |first| first.min(load)));
            if let (Some(part_end), Some(exit)) = (part_end, exit) {
                self.runtimes.push(Runtime {
                    load,
                    part_end,
                    exit,
                });
            }
        } else {
            self.preload_saves = self.preload_saves.saturating_add(saved);
        }
    }

    fn record(
        mut self,
        started: SystemTime,
        ended: SystemTime,
        totals: &mut BTreeMap<&'static str, u64>,
    ) {
        self.runtimes.sort_unstable_by_key(|timing| timing.load);
        if let Some(last) = self.runtimes.last() {
            let gaps = self
                .runtimes
                .windows(2)
                .map(|pair| pair[1].load.saturating_sub(pair[0].part_end))
                .fold(0, u64::saturating_add);
            add(&mut self.counts, "holgap", gaps);
            self.counts
                .insert("holtail", last.exit.saturating_sub(last.part_end));
            self.counts
                .insert("holexit", epoch(ended).saturating_sub(last.exit));
        }
        let load = self.first_load_end.or(self.script_start).and_then(|end| {
            end.checked_sub(epoch(started))?
                .checked_sub(self.preload_saves)
        });
        for (name, value) in [
            ("holload", load),
            ("holscript", span(self.script_start, self.script_end)),
            ("holexport", span(self.script_end, self.export_end)),
        ] {
            if let Some(value) = value {
                self.counts.insert(name, value);
            }
        }
        for (name, value) in self.counts {
            add(totals, name, value);
        }
    }
}

fn add(totals: &mut BTreeMap<&'static str, u64>, name: &'static str, value: u64) {
    let total = totals.entry(name).or_default();
    *total = total.saturating_add(value);
}

fn span(start: Option<u64>, end: Option<u64>) -> Option<u64> {
    end?.checked_sub(start?)
}

fn epoch(time: SystemTime) -> u64 {
    millis(time.duration_since(UNIX_EPOCH).unwrap_or_default())
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

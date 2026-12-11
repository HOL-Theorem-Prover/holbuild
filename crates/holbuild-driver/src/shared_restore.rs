use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Default)]
pub(crate) struct RestorePhases(Mutex<Phases>);

#[derive(Clone, Copy)]
pub(crate) enum Step {
    Probe,
    Place,
    Fetch,
    Heap,
    ModuleCheck,
}

enum Replay {
    Context {
        boundary: usize,
    },
    Prefix {
        boundary: usize,
        steps: usize,
        changed_byte: Option<usize>,
    },
}

#[derive(Default)]
struct Phases {
    probe: Option<Duration>,
    place: Option<Duration>,
    fetch: Option<Duration>,
    heap: Option<Duration>,
    module_check: Option<Duration>,
    fetched: u64,
    fetched_kb: u64,
    heap_kb: u64,
    copied_kb: Option<u64>,
    hits: u64,
    probes: u64,
    index: Option<bool>,
    replay: Option<Replay>,
}

impl RestorePhases {
    pub(crate) fn measure<T>(&self, step: Step, action: impl FnOnce() -> T) -> T {
        let started = Instant::now();
        let result = action();
        let mut phases = self.0.lock().expect("restore phases");
        let elapsed = match step {
            Step::Probe => {
                phases.probes += 1;
                &mut phases.probe
            }
            Step::Place => &mut phases.place,
            Step::Fetch => &mut phases.fetch,
            Step::Heap => &mut phases.heap,
            Step::ModuleCheck => &mut phases.module_check,
        };
        *elapsed.get_or_insert(Duration::ZERO) += started.elapsed();
        result
    }

    pub(crate) fn downloaded(&self, bytes: u64, heap: bool) {
        let mut phases = self.0.lock().expect("restore phases");
        let kb = bytes / 1024;
        phases.fetched += 1;
        phases.fetched_kb += kb;
        if heap {
            phases.heap_kb += kb;
        }
    }

    pub(crate) fn store_hit(&self) {
        self.0.lock().expect("restore phases").hits += 1;
    }

    pub(crate) fn copied(&self, bytes: u64) {
        let mut phases = self.0.lock().expect("restore phases");
        *phases.copied_kb.get_or_insert(0) += bytes / 1024;
    }

    pub(crate) fn index(&self, found: bool) {
        self.0.lock().expect("restore phases").index = Some(found);
    }

    pub(crate) fn resumed_at(&self, boundary: Option<usize>) {
        self.0.lock().expect("restore phases").replay =
            boundary.map(|boundary| Replay::Context { boundary });
    }

    pub(crate) fn resumed_prefix(
        &self,
        boundary: usize,
        steps: usize,
        changed_byte: Option<usize>,
    ) {
        self.0.lock().expect("restore phases").replay = Some(Replay::Prefix {
            boundary,
            steps,
            changed_byte,
        });
    }

    pub(crate) fn record(&self, result: &mut BTreeMap<String, u64>) {
        let phases = self.0.lock().expect("restore phases");
        let ms = |elapsed: Option<Duration>| {
            elapsed.map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        };
        let nonzero = |count| (count != 0).then_some(count);
        let count = |value| u64::try_from(value).ok();
        let (context, prefix, boundary, steps, bytes) = match &phases.replay {
            Some(Replay::Context { boundary }) => (Some(1), None, count(*boundary), None, None),
            Some(Replay::Prefix {
                boundary,
                steps,
                changed_byte,
            }) => (
                None,
                Some(1),
                count(*boundary),
                count(*steps),
                changed_byte.and_then(count),
            ),
            None => (None, None, None, None, None),
        };
        result.extend(
            [
                ("rstprobe", ms(phases.probe)),
                ("rstplace", ms(phases.place)),
                ("rstfetch", ms(phases.fetch)),
                ("rstheap", ms(phases.heap)),
                ("rstmodhash", ms(phases.module_check)),
                ("rstfetchn", nonzero(phases.fetched)),
                (
                    "rstfetchkb",
                    nonzero(phases.fetched).map(|_| phases.fetched_kb),
                ),
                ("rstheapkb", phases.heap.map(|_| phases.heap_kb)),
                ("rstcopykb", phases.copied_kb),
                ("rsthitn", nonzero(phases.hits)),
                ("rstgetn", nonzero(phases.probes)),
                ("rstindexn", phases.index.map(u64::from)),
                ("resctxn", context),
                ("resfpn", prefix),
                ("resboundary", boundary),
                ("resstepn", steps),
                ("resbyten", bytes),
            ]
            .into_iter()
            .filter_map(|(name, value)| Some((name.to_owned(), value?))),
        );
    }
}

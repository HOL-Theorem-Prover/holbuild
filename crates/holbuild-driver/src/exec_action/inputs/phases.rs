use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::Instant;

use holbuild_core::ActionResult;

#[derive(Default)]
pub(in crate::exec_action) struct HydratePhases(Mutex<BTreeMap<&'static str, u64>>);

impl HydratePhases {
    pub(in crate::exec_action) fn measure<T>(
        &self,
        name: &'static str,
        action: impl FnOnce() -> T,
    ) -> T {
        let started = Instant::now();
        let result = action();
        let elapsed = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
        let mut phases = self.0.lock().expect("hydrate timings");
        let value = phases.entry(name).or_default();
        *value = value.saturating_add(elapsed);
        result
    }

    pub(in crate::exec_action) fn count(&self, name: &'static str, count: u64) {
        self.0.lock().expect("hydrate timings").insert(name, count);
    }

    pub(in crate::exec_action) fn record(&self, result: &mut ActionResult) {
        let phases = self.0.lock().expect("hydrate timings");
        result.phases_ms.extend(
            phases
                .iter()
                .map(|(name, count)| ((*name).to_owned(), *count)),
        );
    }
}

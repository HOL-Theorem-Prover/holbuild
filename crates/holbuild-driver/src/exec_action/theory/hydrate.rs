use std::sync::Mutex;

use anyhow::Result;
use holbuild_core::ActionResult;

use crate::theory_cache::TheoryCache;

use super::super::inputs::{HydratePhases, LightInputs, WorkerFiles};
use super::spec::TheorySpec;

pub(super) struct Hydration<'a, 'cache> {
    inputs: &'a WorkerFiles<'cache>,
    cache: &'a TheoryCache<'a>,
    plan: &'a TheorySpec<'a>,
    phases: &'a HydratePhases,
    installed: Mutex<Option<u64>>,
    pub(super) light: Option<LightInputs>,
}

impl<'a, 'cache> Hydration<'a, 'cache> {
    pub(super) fn new(
        inputs: &'a WorkerFiles<'cache>,
        cache: &'a TheoryCache<'a>,
        plan: &'a TheorySpec<'a>,
        lazy: bool,
        phases: &'a HydratePhases,
    ) -> Result<Self> {
        let light = if lazy {
            phases.measure("hyddeps", || {
                inputs.light_inputs(cache, &plan.deps, &plan.files)
            })?
        } else {
            None
        };
        let hydration = Self {
            inputs,
            cache,
            plan,
            phases,
            installed: Mutex::default(),
            light,
        };
        if hydration.light.is_none() {
            hydration.install()?;
        } else {
            phases.measure("hydsave", || {
                inputs.resident.lock().expect("action resident").save()
            })?;
        }
        Ok(hydration)
    }

    pub(super) fn install(&self) -> Result<()> {
        let mut installed = self.installed.lock().expect("dependency hydration");
        if installed.is_none() {
            let resident = &self.inputs.resident;
            resident.lock().expect("action resident").discard_record()?;
            let count = self.phases.measure("hyddeps", || {
                self.inputs.restore_dependencies(
                    self.cache,
                    &self.plan.deps,
                    &self.plan.files,
                    self.phases,
                )
            })?;
            self.phases.measure("hydsave", || {
                resident.lock().expect("action resident").save()
            })?;
            *installed = Some(count);
        }
        Ok(())
    }

    pub(super) fn record(&self, result: &mut ActionResult) {
        if let Some(light) = &self.light {
            result
                .phases_ms
                .insert("hydlightn".into(), light.uninstalled);
        }
        let installed = self.installed.lock().expect("dependency hydration");
        if let Some(count) = installed.filter(|count| *count != 0) {
            result.phases_ms.insert("hydinstn".into(), count);
        }
        let hits = self
            .inputs
            .resident
            .lock()
            .expect("action resident")
            .stat_hits();
        if hits != 0 {
            result.phases_ms.insert("hydstatn".into(), hits);
        }
    }
}

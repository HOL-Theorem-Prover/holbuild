use std::collections::BTreeMap;

use anyhow::Result;
use holbuild_core::ActionPolicy;
use serde::Deserialize;

use super::package_relative;

#[derive(Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(super) struct Declaration {
    deps: Vec<String>,
    loads: Vec<String>,
    extra_inputs: Vec<String>,
    extra_deps: Vec<String>,
    impure: bool,
    cache: Option<bool>,
    always_reexecute: bool,
}

pub(crate) struct ActionRules {
    pub(crate) deps: Vec<String>,
    pub(crate) loads: Vec<String>,
    pub(crate) inputs: Vec<String>,
    pub(crate) execution: ActionPolicy,
    pub(super) impure: bool,
    pub(super) cache: bool,
    pub(super) always_reexecute: bool,
}

pub(super) fn parse(
    entries: BTreeMap<String, Declaration>,
) -> Result<BTreeMap<String, ActionRules>> {
    entries
        .into_iter()
        .map(|(name, action)| {
            let rules = action.resolve(&name)?;
            Ok((name, rules))
        })
        .collect()
}

impl Declaration {
    fn resolve(self, name: &str) -> Result<ActionRules> {
        for (key, paths) in [
            ("extra_inputs", &self.extra_inputs),
            ("extra_deps", &self.extra_deps),
        ] {
            let field = format!("actions.{name}.{key}");
            for path in paths {
                package_relative(&field, path)?;
            }
        }
        let enabled = self.cache.unwrap_or(true);
        let rerun = self.impure || self.always_reexecute;
        let execution = ActionPolicy {
            cache: enabled && !rerun,
            always_reexecute: rerun,
        };
        Ok(ActionRules {
            deps: self.deps,
            loads: self.loads,
            inputs: self
                .extra_inputs
                .into_iter()
                .chain(self.extra_deps)
                .collect(),
            execution,
            impure: self.impure,
            cache: enabled,
            always_reexecute: self.always_reexecute,
        })
    }
}

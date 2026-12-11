use std::num::NonZeroUsize;

use crate::cli::Invocation;
use crate::execution_options::metadata_timeout;

pub(crate) struct BuildCache {
    pub(crate) disabled: bool,
    pub(crate) allow_timeout_discrepancy: bool,
    pub(crate) prefetch: Option<usize>,
}

impl BuildCache {
    pub(crate) fn read(invocation: &Invocation) -> Self {
        Self {
            disabled: invocation.flag("no-cache"),
            allow_timeout_discrepancy: invocation.flag("allow-cache-timeout-discrepancy"),
            prefetch: invocation
                .value("prefetch-concurrency")
                .and_then(|value| value.parse::<NonZeroUsize>().ok())
                .map(NonZeroUsize::get),
        }
    }

    pub(crate) fn accepts_build_timeout(&self, metadata: &str, requested: Option<f64>) -> bool {
        metadata_timeout(metadata).is_ok_and(|built| {
            self.allow_timeout_discrepancy
                || requested.is_none_or(|want| built.is_some_and(|built| built <= want))
        })
    }
}

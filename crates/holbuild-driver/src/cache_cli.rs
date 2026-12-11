use std::num::NonZeroUsize;

use crate::cli::Invocation;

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
}

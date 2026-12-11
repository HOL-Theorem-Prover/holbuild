use std::path::Path;

use crate::cli::Invocation;
use anyhow::Result;
use holbuild_core::sha256_hex;

pub(crate) struct RemoteOptions {
    pub(crate) coordinator: String,
    pub(crate) remote_only: bool,
    pub(crate) mode: RemoteMode,
    pub(crate) priority: i32,
    pub(crate) speculative_loading: Option<u32>,
    pub(crate) probe: Option<bool>,
}

pub(crate) enum RemoteMode {
    Build,
    Detach,
    Attach(String),
}

impl RemoteOptions {
    pub(super) fn reattach_args(&self) -> String {
        use std::fmt::Write as _;
        let mut args = String::new();
        if self.priority != 0 {
            let _ = write!(args, " --priority {}", self.priority);
        }
        if let Some(loading) = self.speculative_loading {
            let _ = write!(args, " --speculative-loading={loading}");
        }
        args
    }

    pub(crate) fn read(invocation: &Invocation) -> Result<Option<Self>> {
        let Some(coordinator) = invocation.value("remote-exec") else {
            return Ok(None);
        };
        let mode = if invocation.flag("detach") {
            RemoteMode::Detach
        } else {
            invocation
                .value("attach")
                .cloned()
                .map_or(RemoteMode::Build, RemoteMode::Attach)
        };
        let priority = invocation
            .value("priority")
            .map(|value| {
                value
                    .parse::<i32>()
                    .map_err(|_| anyhow::anyhow!("--priority must be an integer"))
            })
            .transpose()?
            .unwrap_or_default();
        let speculative_loading = invocation
            .value("speculative-loading")
            .map(|value| {
                value
                    .parse::<u32>()
                    .ok()
                    .filter(|value| (1..=64).contains(value))
                    .ok_or_else(|| {
                        anyhow::anyhow!("--speculative-loading expects an integer from 1 to 64")
                    })
            })
            .transpose()?;
        let probe = if invocation.flag("no-probe") {
            Some(false)
        } else {
            invocation.flag("probe").then_some(true)
        };
        Ok(Some(Self {
            coordinator: coordinator.clone(),
            remote_only: invocation.flag("remote-only"),
            mode,
            priority,
            speculative_loading,
            probe,
        }))
    }
}

pub(super) fn checkout_id(project_root: &Path) -> String {
    let configured = std::env::var_os("HOLBUILD_CHECKOUT_ROOT").filter(|root| !root.is_empty());
    let root = configured.map_or_else(
        || project_root.to_path_buf(),
        |root| std::fs::canonicalize(&root).unwrap_or_else(|_| root.into()),
    );
    let host = rustix::system::uname();
    sha256_hex(format!(
        "host={}\nroot={}\n",
        host.nodename().to_string_lossy(),
        root.display()
    ))
}

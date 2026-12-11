use std::env;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{file_sha256, sha256_hex};

pub(crate) const SESSION_FILES: [&str; 4] = [
    "sml/bounded_output.sml",
    "sml/holbuild_runtime.sml",
    "sml/sha256.sml",
    "sml/fingerprint_runtime.sml",
];

const ACTION_RUNTIME: &[&str] = &[
    "ahead_load_runtime.sml",
    "checkpoint_save_runtime.sml",
    "deferred_proofs_runtime.sml",
    "diagnostic_limits.sml",
    "proof_runtime.sml",
    "tactic_compat_runtime.sml",
    "termination_checkpoint_runtime.sml",
];

pub(crate) fn action_identity() -> Result<String> {
    let runtime = root();
    let mut paths: Vec<_> = ACTION_RUNTIME
        .iter()
        .map(|name| format!("sml/{name}"))
        .collect();
    paths.extend(SESSION_FILES.map(str::to_owned));
    paths.extend(crate::toolchain::ANALYSER_SOURCES.iter().map(|name| {
        name.strip_prefix("../").map_or_else(
            || format!("sml/analyser/{name}"),
            |name| format!("sml/{name}"),
        )
    }));
    paths.sort_unstable();
    paths.dedup();
    let mut record = String::from("holbuild-runtime-v1\n");
    for path in paths {
        let hash = file_sha256(&runtime.join(&path))?;
        writeln!(record, "{path} {hash}")?;
    }
    Ok(sha256_hex(record))
}

/// Where the SML runtime sources are: next to an installed binary, else the
/// source tree this binary was built from.
pub(crate) fn root() -> PathBuf {
    let installed = env::current_exe()
        .and_then(fs::canonicalize)
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join("..")))
        .and_then(|prefix| {
            [prefix.join("share/holbuild"), prefix]
                .into_iter()
                .find(|dir| has_runtime(dir))
        });
    installed
        .and_then(|dir| fs::canonicalize(dir).ok())
        .unwrap_or_else(|| {
            let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
            fs::canonicalize(&source).unwrap_or(source)
        })
}

fn has_runtime(dir: &Path) -> bool {
    dir.join("sml/holbuild_runtime.sml").is_file()
}

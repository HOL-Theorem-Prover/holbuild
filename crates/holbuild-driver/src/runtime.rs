use std::env;
use std::fs;
use std::path::{Path, PathBuf};

pub(crate) const SESSION_FILES: [&str; 4] = [
    "sml/bounded_output.sml",
    "sml/holbuild_runtime.sml",
    "sml/sha256.sml",
    "sml/fingerprint_runtime.sml",
];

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

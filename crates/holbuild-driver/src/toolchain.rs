use std::env;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

use anyhow::{Context, Result, anyhow, bail};
use rustix::fs::{Access, access};

use crate::kv;
use crate::project::HolDependency;
use crate::runtime;
use holbuild_core::{CacheClient, RecordLock, file_sha256, sha256_hex};

use crate::files::write_atomic;
use crate::toolchain_archive::ToolchainArchive;

const TOOLCHAIN_FORMAT: &str = "holbuild-hol-toolchain-v2";
const BUILD_ARGS: &str = "--no-helpdocs --seq=tools/sequences/upto-hol";
const SOURCE_MANIFEST_HEADER: &str = "# holbuild-hol-source-manifest-v4\n";
const ANALYSER_FORMAT: &str = "holbuild-hol-analyser-v2";
const ANALYSER_PROTOCOL: &str = "1";
pub(crate) const ANALYSER_SOURCES: [&str; 20] = [
    "../sha256.sml",
    "../bounded_output.sml",
    "../spawn.sml",
    "../temp_path.sml",
    "../hash.sml",
    "analysis_protocol.sml",
    "dependency_extract.sml",
    "theory_span_extract.sml",
    "../proof_ir_types.sml",
    "../proof_ir.sml",
    "proof_step_plan_adapter_legacy.sml",
    "proof_step_plan_adapter_shared.sml",
    "tactic_leaf_program_local.sml",
    "tactic_leaf_program_upstream.sml",
    "tactic_parse_capabilities.sml",
    "tactic_parse_adapter_legacy.sml",
    "tactic_parse_adapter_token_spans.sml",
    "proof_ir_extract.sml",
    "analyser_main.sml",
    "holbuild-hol-analyser-script.sml",
];
const GIT_SAFETY: [&str; 6] = [
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "protocol.file.allow=never",
];

/// A built HOL toolchain in the shared cache, and its dependency analyser.
pub(crate) struct Toolchain {
    pub(crate) holdir: PathBuf,
    /// Names what theory and library actions see of the toolchain.
    pub(crate) action_key: String,
    /// Names the exact HOL binaries; hashed on first use, as a build with
    /// nothing to do never needs it.
    exact_key: OnceLock<String>,
    _usage: RecordLock,
    pub(crate) analyser: PathBuf,
    /// Names what the analyser's answers depend on.
    pub(crate) analyser_identity: String,
}

/// The `theory-toolchain` file of a built toolchain.
struct TheoryToolchain {
    key: String,
    hol_source: String,
}

impl Toolchain {
    /// The cached toolchain for HOL, which must already be built.
    pub(crate) fn cached(
        hol: &HolDependency,
        cache_root: &Path,
        remote: Option<&CacheClient>,
        offline: bool,
    ) -> Result<Self> {
        let key = local_key(&hol.rev)?;
        let root = cache_root.join("hol-toolchains");
        let entry = root.join(&key);
        let locks = root.join(".locks");
        fs::create_dir_all(&locks)?;
        let lock_name = format!("hol-toolchain-{key}.lock");
        let usage_path = locks.join(format!("{lock_name}.usage"));
        let holdir = entry.join("hol");
        let analyser_key = analyser_key()?;
        let analyser_dir = entry.join("analysers").join(&analyser_key);
        let analyser = analyser_dir.join("bin/holbuild-hol-analyser");
        if !entry.join("build.ok").exists() {
            let _lock = RecordLock::exclusive(&locks.join(lock_name))?;
            if !entry.exists() {
                if offline {
                    bail!(
                        "offline: cannot restore HOL toolchain at {}; run once without --offline (and unset HOLBUILD_OFFLINE) to prepare it",
                        holdir.display()
                    );
                }
                if let Some(remote) = remote {
                    let _usage = RecordLock::exclusive(&usage_path)?;
                    ToolchainArchive::new(remote, &entry, &key)?.prepare(
                        &entry,
                        |hash| finish_restore(&entry, &holdir, &analyser, hash),
                        || cold_toolchain(hol, &entry),
                    )?;
                }
            }
        }
        let usage = RecordLock::shared(&usage_path)?;
        let theory = TheoryToolchain::read(&entry.join("theory-toolchain"));
        let ready = entry.join("build.ok").exists()
            && ["bin/hol", "bin/Holmake", "bin/build"]
                .iter()
                .all(|bin| executable(&holdir.join(bin)))
            && holdir.join("bin/hol.state").is_file()
            && holdir.join(".git").exists()
            && first_line_is(
                &entry.join("hol-source.manifest.toml"),
                SOURCE_MANIFEST_HEADER,
            )
            && executable(&analyser)
            && analyser_dir.join("build.ok").exists()
            && clean_checkout(&holdir, offline)?;
        let theory = match theory {
            Some(theory) if ready => theory,
            _ => return cold_toolchain(hol, &entry),
        };
        fs::write(entry.join("last-used"), "").ok();
        Ok(Self {
            exact_key: OnceLock::new(),
            _usage: usage,
            action_key: theory.key,
            analyser_identity: sha256_hex(format!(
                "hol_source={}\nanalyser={analyser_key}",
                theory.hol_source
            )),
            holdir,
            analyser,
        })
    }
}

impl Toolchain {
    pub(crate) fn exact_key(&self) -> Result<&str> {
        if let Some(key) = self.exact_key.get() {
            return Ok(key);
        }
        let key = exact_key(&self.holdir)?;
        Ok(self.exact_key.get_or_init(|| key))
    }
}

impl TheoryToolchain {
    fn read(path: &Path) -> Option<Self> {
        let text = fs::read_to_string(path).ok()?;
        let key = kv::find(&text, "key")?;
        let hol_source = kv::find(&text, "hol_source")?;
        let hex_key = key.len() == 64 && key.bytes().all(|byte| byte.is_ascii_hexdigit());
        hex_key.then(|| Self {
            key: key.to_owned(),
            hol_source: hol_source.to_owned(),
        })
    }
}

/// The holbuild cache directory.
pub(crate) fn cache_root() -> Result<PathBuf> {
    let root = env::var_os("HOLBUILD_CACHE")
        .map(PathBuf::from)
        .or_else(|| env::var_os("XDG_CACHE_HOME").map(|dir| Path::new(&dir).join("holbuild")))
        .or_else(|| env::var_os("HOME").map(|home| Path::new(&home).join(".cache/holbuild")))
        .ok_or_else(|| anyhow!("cannot find a cache directory: set HOLBUILD_CACHE or HOME"))?;
    Ok(std::path::absolute(root)?)
}

fn local_key(rev: &str) -> Result<String> {
    let poly = env::var_os("HOLBUILD_POLY").unwrap_or_else(|| OsString::from("poly"));
    let version = Command::new(&poly)
        .arg("-v")
        .output()
        .with_context(|| format!("cannot run {} -v", poly.display()))?;
    let version = String::from_utf8_lossy(&version.stdout).trim().to_owned();
    let rts = version
        .split_once("RTS version:")
        .and_then(|(_, rest)| rest.split_whitespace().next())
        .unwrap_or(&version);
    let poly_path = fs::canonicalize(find_program(&poly)?)?;
    Ok(sha256_hex(format!(
        "{TOOLCHAIN_FORMAT}\nrev={rev}\npoly_rts={rts}\npoly_path={}\nbuild_args={BUILD_ARGS}",
        poly_path.display()
    )))
}

fn find_program(name: &OsStr) -> Result<PathBuf> {
    let path = Path::new(name);
    if path.components().count() > 1 {
        return Ok(path.to_path_buf());
    }
    let search = env::var_os("PATH").unwrap_or_default();
    env::split_paths(&search)
        .map(|dir| dir.join(path))
        .find(|candidate| executable(candidate))
        .ok_or_else(|| anyhow!("{} not found on PATH", path.display()))
}

fn analyser_key() -> Result<String> {
    let dir = env::var_os("HOLBUILD_ANALYSER_SRC")
        .map_or_else(|| runtime::root().join("sml/analyser"), PathBuf::from);
    let hashes = ANALYSER_SOURCES
        .iter()
        .map(|file| {
            let path = dir.join(file);
            let hash =
                file_sha256(&path).with_context(|| format!("cannot read {}", path.display()))?;
            Ok(format!("{file}={hash}"))
        })
        .collect::<Result<Vec<String>>>()?;
    let source_hash = sha256_hex(hashes.join("\n"));
    Ok(sha256_hex(format!(
        "{ANALYSER_FORMAT}\nprotocol={ANALYSER_PROTOCOL}\nsource_hash={source_hash}"
    )))
}

fn exact_key(holdir: &Path) -> Result<String> {
    let hol = file_sha256(&holdir.join("bin/hol"))?;
    let state = file_sha256(&holdir.join("bin/hol.state"))?;
    Ok(sha256_hex(kv::render(&[
        "holbuild-toolchain-v1".to_owned(),
        "kernel_variant=stdknl".to_owned(),
        format!("hol={hol}"),
        format!("base_state={state}"),
    ])))
}

fn clean_checkout(holdir: &Path, offline: bool) -> Result<bool> {
    let mut git = Command::new("git");
    git.env("GIT_OPTIONAL_LOCKS", "0");
    if offline {
        git.env("GIT_ALLOW_PROTOCOL", "");
    }
    let status = git
        .args(GIT_SAFETY)
        .arg("-C")
        .arg(holdir)
        .args(["status", "--porcelain", "--ignored=no"])
        .output()
        .context("cannot run git")?;
    Ok(status.status.success() && String::from_utf8_lossy(&status.stdout).trim().is_empty())
}

fn executable(path: &Path) -> bool {
    path.is_file() && access(path, Access::EXEC_OK).is_ok()
}

fn first_line_is(path: &Path, line: &str) -> bool {
    fs::read(path).is_ok_and(|text| text.starts_with(line.as_bytes()))
}

fn cold_toolchain<T>(hol: &HolDependency, entry: &Path) -> Result<T> {
    bail!(
        "HOL toolchain {} at {} is not built in {}; this holbuild cannot build HOL toolchains yet",
        hol.git,
        hol.rev,
        entry.display()
    )
}

fn finish_restore(entry: &Path, holdir: &Path, analyser: &Path, hash: &str) -> Result<()> {
    let good = ["bin/hol", "bin/Holmake", "bin/build"]
        .iter()
        .all(|bin| executable(&holdir.join(bin)))
        && holdir.join("bin/hol.state").is_file()
        && first_line_is(
            &entry.join("hol-source.manifest.toml"),
            SOURCE_MANIFEST_HEADER,
        )
        && TheoryToolchain::read(&entry.join("theory-toolchain")).is_some();
    if !good {
        bail!("restored HOL toolchain failed final validation");
    }
    let bindir = analyser
        .parent()
        .context("missing analyser bin directory")?;
    fs::create_dir_all(bindir)?;
    let sources = env::var_os("HOLBUILD_ANALYSER_SRC")
        .map_or_else(|| runtime::root().join("sml/analyser"), PathBuf::from);
    let polyc = env::var_os("HOLBUILD_POLYC").unwrap_or_else(|| OsString::from("polyc"));
    let status = Command::new(polyc)
        .current_dir(holdir)
        .env("HOLBUILD_HOLDIR", holdir)
        .env("HOLBUILD_ANALYSER_SRC", &sources)
        .arg("-o")
        .arg(analyser)
        .arg(sources.join("holbuild-hol-analyser-script.sml"))
        .status()?;
    if !status.success() || !executable(analyser) {
        bail!(
            "analyser build did not produce executable: {}",
            analyser.display()
        );
    }
    let analyser_dir = bindir.parent().context("missing analyser directory")?;
    write_atomic(&analyser_dir.join("build.ok"), "ok\n")?;
    write_atomic(&entry.join("archive-blob"), &format!("{hash}\n"))?;
    write_atomic(&entry.join("build.ok"), "ok\n")?;
    Ok(())
}

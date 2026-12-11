mod adoption;
mod bootstrap;
mod source_manifest;

pub(crate) use source_manifest::read_package_manifest;

use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::{self, File, OpenOptions};
use std::num::NonZeroU32;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

use anyhow::{Context, Result, anyhow, bail};
use rustix::fs::{Access, FlockOperation, access, flock};

use holbuild_core::{
    CacheClient, ChildOutput, ChildSpec, RecordLock, Supervised, file_sha256, sha256_hex,
};

use crate::files::write_atomic;

use crate::kv;
use crate::project::{GitDependency, require_online};
use crate::runtime;
use crate::toolchain_archive::ToolchainArchive;

const TOOLCHAIN_FORMAT: &str = "holbuild-hol-toolchain-v2";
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

#[derive(Clone, Copy)]
pub(crate) enum Kernel {
    Standard,
    Tracing,
}

impl Kernel {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Standard => "stdknl",
            Self::Tracing => "trknl",
        }
    }

    fn build_args(self) -> &'static str {
        match self {
            Self::Standard => "--no-helpdocs --seq=tools/sequences/upto-hol",
            Self::Tracing => "--no-helpdocs --seq=tools/sequences/upto-hol --trknl",
        }
    }
}

/// A built HOL toolchain in the shared cache, and its dependency analyser.
pub(crate) struct Toolchain {
    pub(crate) holdir: PathBuf,
    /// Names what theory and library actions see of the toolchain.
    pub(crate) action_key: String,
    /// Names the exact HOL binaries; hashed on first use, as a build with
    /// nothing to do never needs it.
    exact_key: OnceLock<String>,
    kernel: Kernel,
    pub(crate) analyser: PathBuf,
    /// Names what the analyser's answers depend on.
    pub(crate) analyser_identity: String,
    _usage: RecordLock,
}

/// The `theory-toolchain` file of a built toolchain.
struct TheoryToolchain {
    key: String,
    hol_source: String,
}

impl Toolchain {
    pub(crate) fn tracing(&self) -> bool {
        matches!(self.kernel, Kernel::Tracing)
    }

    pub(crate) fn holdir_for(
        hol: &GitDependency,
        cache_root: &Path,
        kernel: Kernel,
    ) -> Result<PathBuf> {
        Ok(Entry::new(hol, cache_root, kernel)?.holdir)
    }

    pub(crate) fn ensure(
        hol: &GitDependency,
        cache_root: &Path,
        kernel: Kernel,
        jobs: Option<usize>,
        remote: Option<&CacheClient>,
    ) -> Result<Self> {
        Self::open(hol, cache_root, kernel, None, |entry, analyser, _| {
            entry.ensure_ready(hol, analyser, jobs, remote, LocalToolchain::Allowed)
        })
    }

    pub(crate) fn ensure_for_action(
        hol: &GitDependency,
        cache_root: &Path,
        remote: &CacheClient,
        environment: Vec<(OsString, OsString)>,
    ) -> Result<Self> {
        Self::open(
            hol,
            cache_root,
            Kernel::Standard,
            Some(environment),
            |entry, analyser, usage| {
                entry.reconcile(remote, usage, analyser);
                entry.ensure_ready(hol, analyser, Some(1), Some(remote), LocalToolchain::Adopt)
            },
        )
    }

    pub(crate) fn restore(
        hol: &GitDependency,
        cache_root: &Path,
        kernel: Kernel,
        remote: Option<&CacheClient>,
    ) -> Result<Self> {
        Self::open(hol, cache_root, kernel, None, |entry, analyser, _| {
            entry.ensure_ready(hol, analyser, None, remote, LocalToolchain::Forbidden)
        })
    }

    pub(crate) fn cached_for_run(hol: &GitDependency, cache_root: &Path) -> Result<Self> {
        Self::open(hol, cache_root, Kernel::Standard, None, |entry, _, _| {
            if entry.validate(hol, true)?
                && entry.manifest_built()
                && let Some(theory) = TheoryToolchain::read(&entry.dir.join("theory-toolchain"))
            {
                return Ok(theory);
            }
            bail!(
                "HOL toolchain {} at {} is not built in {}; this holbuild cannot build HOL toolchains yet",
                hol.git,
                hol.rev,
                entry.dir.display()
            )
        })
    }

    fn open(
        hol: &GitDependency,
        cache_root: &Path,
        kernel: Kernel,
        environment: Option<Vec<(OsString, OsString)>>,
        prepare: impl FnOnce(&Entry, &Analyser, &RecordLock) -> Result<TheoryToolchain>,
    ) -> Result<Self> {
        let mut entry = Entry::new(hol, cache_root, kernel)?;
        entry.environment = environment;
        let analyser = Analyser::new(&entry.dir)?;
        let usage = entry.hold_usage()?;
        let theory = prepare(&entry, &analyser, &usage)?;
        fs::write(entry.dir.join("last-used"), "").ok();
        let action_key = match kernel {
            Kernel::Standard => theory.key,
            Kernel::Tracing => exact_key(&entry.holdir, kernel)?,
        };
        Ok(Self {
            exact_key: OnceLock::new(),
            kernel,
            action_key,
            analyser_identity: sha256_hex(format!(
                "hol_source={}\nanalyser={}",
                theory.hol_source, analyser.key
            )),
            holdir: entry.holdir,
            analyser: analyser.bin,
            _usage: usage,
        })
    }

    pub(crate) fn remember_exact_key(&self, key: &str) {
        self.exact_key.set(key.to_owned()).ok();
    }

    pub(crate) fn exact_key(&self) -> Result<&str> {
        if let Some(key) = self.exact_key.get() {
            return Ok(key);
        }
        let key = exact_key(&self.holdir, self.kernel)?;
        Ok(self.exact_key.get_or_init(|| key))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LocalToolchain {
    Allowed,
    Adopt,
    Forbidden,
}

#[derive(Debug)]
pub(crate) struct NotRestored {
    rev: String,
    key: String,
    archive: String,
}

impl std::fmt::Display for NotRestored {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            out,
            "the HOL toolchain could not be restored from a cache, and --remote-only builds nothing locally (HOL rev {}, toolchain key {}, remote archive key {})",
            self.rev, self.key, self.archive
        )
    }
}

impl std::error::Error for NotRestored {}

struct Entry {
    dir: PathBuf,
    holdir: PathBuf,
    lock: PathBuf,
    mutation: PathBuf,
    poly: Poly,
    material: String,
    kernel: Kernel,
    environment: Option<Vec<(OsString, OsString)>>,
}

impl Entry {
    fn new(hol: &GitDependency, cache_root: &Path, kernel: Kernel) -> Result<Self> {
        let poly = Poly::discover()?;
        let material = poly.key_material(&hol.rev, kernel);
        let key = sha256_hex(&material);
        let toolchains = cache_root.join("hol-toolchains");
        let locks = toolchains.join(".locks");
        let dir = toolchains.join(&key);
        Ok(Self {
            holdir: dir.join("hol"),
            dir,
            lock: locks.join(format!("hol-toolchain-{key}.lock")),
            mutation: locks.join(format!("hol-toolchain-{key}.lock.mutation")),
            poly,
            material,
            kernel,
            environment: None,
        })
    }

    fn hold_usage(&self) -> Result<RecordLock> {
        if let Some(dir) = self.lock.parent() {
            fs::create_dir_all(dir)?;
        }
        Ok(RecordLock::shared(&self.lock.with_extension("lock.usage"))?)
    }

    fn ensure_ready(
        &self,
        hol: &GitDependency,
        analyser: &Analyser,
        jobs: Option<usize>,
        remote: Option<&CacheClient>,
        local: LocalToolchain,
    ) -> Result<TheoryToolchain> {
        let theory_path = self.dir.join("theory-toolchain");
        if self.validate(hol, local == LocalToolchain::Allowed)?
            && self.manifest_built()
            && analyser.built()
            && let Some(theory) = TheoryToolchain::read(&theory_path)
        {
            return Ok(theory);
        }
        let _lock = bootstrap::BuildLock::acquire(&self.lock)?;
        self.await_previous_mutation()?;
        let replaced = crate::archive::toolchain_replaced(&self.dir);
        if replaced.is_dir() && !self.dir.join("build.ok").is_file() {
            if self.dir.exists() {
                fs::remove_dir_all(&self.dir)?;
            }
            fs::rename(replaced, &self.dir)?;
        }
        let theory = if self.validate(hol, local != LocalToolchain::Adopt)? {
            TheoryToolchain::read(&theory_path)
        } else {
            None
        };
        let theory = if let Some(theory) = theory {
            crate::files::test_signal("HOLBUILD_TEST_TOOLCHAIN_REVALIDATED")?;
            theory
        } else {
            self.restore_or_build(hol, jobs, remote, local)?
        };
        if !self.manifest_built() {
            source_manifest::generate(self)?;
        }
        analyser.build(self)?;
        Ok(theory)
    }

    fn restore_or_build(
        &self,
        hol: &GitDependency,
        jobs: Option<usize>,
        remote: Option<&CacheClient>,
        local: LocalToolchain,
    ) -> Result<TheoryToolchain> {
        let key = sha256_hex(&self.material);
        let refused = |archive| NotRestored {
            rev: hol.rev.clone(),
            key: key.clone(),
            archive,
        };
        if local == LocalToolchain::Forbidden && remote.is_none() {
            let identity = ToolchainArchive::identity(&self.dir, &key)?;
            return Err(refused(holbuild_core::remote_action_key(&identity)).into());
        }
        require_online(&format!(
            "prepare HOL toolchain {} at {}",
            hol.rev,
            self.holdir.display()
        ))?;
        let build = || {
            crate::files::test_signal("HOLBUILD_TEST_TOOLCHAIN_LOCAL_FALLBACK")?;
            self.build_entry(hol, jobs)
        };
        let Some(remote) = remote else {
            return build();
        };
        if self.dir.exists() {
            fs::remove_dir_all(&self.dir)?;
        }
        let archive = ToolchainArchive::new(remote, &self.dir, &key)?;
        if local == LocalToolchain::Forbidden {
            let refused = refused(archive.remote_key());
            return match archive.restore_required(&self.dir, |digest| self.finish_restore(digest)) {
                Ok(Some(theory)) => Ok(theory),
                Ok(None) => Err(refused.into()),
                Err(error) => Err(error.context(refused)),
            };
        }
        archive.prepare(
            &self.dir,
            |digest| self.finish_restore(digest),
            build,
            local == LocalToolchain::Adopt,
        )
    }

    fn finish_restore(&self, digest: &str) -> Result<TheoryToolchain> {
        crate::files::test_signal("HOLBUILD_TEST_TOOLCHAIN_RENAMED")?;
        let theory = self.checked_archive()?;
        write_atomic(&self.dir.join("archive-blob"), &format!("{digest}\n"))?;
        write_atomic(&self.dir.join("build.ok"), "ok\n")?;
        Ok(theory)
    }

    fn checked_archive(&self) -> Result<TheoryToolchain> {
        let theory = TheoryToolchain::read(&self.dir.join("theory-toolchain"));
        if self.built()
            && self.holdir.join(".git").exists()
            && clean_status(&self.holdir)?.is_empty()
            && self.heap_loads()
            && let Some(theory) = theory
        {
            return Ok(theory);
        }
        bail!("restored HOL toolchain failed final validation")
    }

    fn heap_loads(&self) -> bool {
        self.run(
            &self.holdir.join("bin/hol"),
            vec![
                "--noconfig".into(),
                "--holstate".into(),
                self.holdir.join("bin/hol.state").into_os_string(),
            ],
            &self.holdir,
            Vec::new(),
            None,
        )
        .is_ok()
    }

    fn manifest_built(&self) -> bool {
        first_line_is(
            &self.dir.join("hol-source.manifest.toml"),
            source_manifest::HEADER,
        )
    }

    fn validate(&self, hol: &GitDependency, check_checkout: bool) -> Result<bool> {
        if !self.dir.join("build.ok").is_file() {
            return Ok(false);
        }
        let invalid = |message: &str| {
            require_online(&format!(
                "repair HOL toolchain {} at {}",
                hol.rev,
                self.holdir.display()
            ))?;
            bail!(
                "{message}\nremove it with: rm -rf {}",
                shell_word(self.dir.as_os_str())
            );
        };
        if !self.built() {
            return invalid(&format!(
                "broken HOL toolchain cache entry: {}",
                self.dir.display()
            ));
        }
        if !check_checkout {
            return Ok(true);
        }
        if !self.holdir.join(".git").exists() {
            return Ok(false);
        }
        let status = clean_status(&self.holdir)?;
        if status.is_empty() {
            Ok(true)
        } else {
            invalid(&format!(
                "dirty HOL toolchain cache entry: {}\n{status}",
                self.dir.display()
            ))
        }
    }

    fn built(&self) -> bool {
        ["bin/hol", "bin/Holmake", "bin/build"]
            .iter()
            .all(|bin| executable(&self.holdir.join(bin)))
            && self.holdir.join("bin/hol.state").is_file()
    }

    fn await_previous_mutation(&self) -> Result<()> {
        let lease = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&self.mutation)?;
        flock(&lease, FlockOperation::LockExclusive).with_context(|| {
            format!(
                "could not acquire HOL toolchain mutation lease: {}",
                self.mutation.display()
            )
        })?;
        Ok(())
    }

    fn run(
        &self,
        program: &Path,
        args: Vec<OsString>,
        cwd: &Path,
        env: Vec<(OsString, OsString)>,
        redacted: Option<&str>,
    ) -> Result<String> {
        let temp = tempfile::Builder::new()
            .prefix("holbuild-toolchain")
            .tempdir()?;
        let log = temp.path().join("output");
        let command = std::iter::once(program.as_os_str())
            .chain(args.iter().map(OsString::as_os_str))
            .map(shell_word)
            .collect::<Vec<_>>()
            .join(" ");
        let mut spec = ChildSpec {
            program: program.as_os_str().to_owned(),
            args,
            env,
            dir: cwd.to_owned(),
            output: ChildOutput::File(log.clone()),
            oom_score: None,
            mutation_lease: Some(self.mutation.clone()),
        };
        let status = if let Some(environment) = &self.environment {
            let overrides = std::mem::take(&mut spec.env);
            spec.env.extend(environment.iter().cloned());
            spec.env.extend(overrides);
            Supervised::spawn_isolated(&spec, None)?
        } else {
            Supervised::spawn(&spec)?
        }
        .wait()?;
        let content = fs::read(&log)?;
        let text = String::from_utf8_lossy(&content);
        if status.code != 0 {
            if let Some(redacted) = redacted {
                bail!("{redacted}");
            }
            bail!(
                "command failed: cd {} && {command}\n{text}",
                shell_word(cwd.as_os_str())
            );
        }
        Ok(text.into_owned())
    }
}

fn shell_word(value: &OsStr) -> String {
    format!("'{}'", value.to_string_lossy().replace('\'', "'\\''"))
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

pub(crate) fn hol_run_args(state: &Path, max_heap: Option<NonZeroU32>) -> Vec<OsString> {
    let mut args = vec!["--gcthreads=1".into()];
    if let Some(heap) = max_heap {
        args.extend(["--maxheap".into(), heap.to_string().into()]);
    }
    args.extend([
        "run".into(),
        "--noconfig".into(),
        "--holstate".into(),
        state.into(),
    ]);
    args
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

struct Poly {
    command: PathBuf,
    path: PathBuf,
    version: String,
}

impl Poly {
    fn discover() -> Result<Self> {
        let command =
            env::var_os("HOLBUILD_POLY").map_or_else(|| PathBuf::from("poly"), PathBuf::from);
        let result = Command::new(&command)
            .arg("-v")
            .output()
            .with_context(|| format!("cannot run {} -v", command.display()))?;
        if !result.status.success() {
            bail!(
                "command failed: {} -v\n{}{}",
                shell_word(command.as_os_str()),
                String::from_utf8_lossy(&result.stdout),
                String::from_utf8_lossy(&result.stderr)
            );
        }
        let version = String::from_utf8_lossy(&result.stdout).trim().to_owned();
        let path = fs::canonicalize(find_program(command.as_os_str())?)?;
        Ok(Self {
            command,
            path,
            version,
        })
    }

    fn release(&self) -> &str {
        self.version
            .split_once("RTS version:")
            .map_or(self.version.as_str(), |(head, _)| head.trim())
    }

    fn key_material(&self, rev: &str, kernel: Kernel) -> String {
        let rts = self
            .version
            .split_once("RTS version:")
            .and_then(|(_, rest)| rest.split_whitespace().next())
            .unwrap_or(&self.version);
        format!(
            "{TOOLCHAIN_FORMAT}\nrev={rev}\npoly_rts={rts}\npoly_path={}\nbuild_args={}",
            self.path.display(),
            kernel.build_args()
        )
    }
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

struct Analyser {
    source: PathBuf,
    bin: PathBuf,
    key: String,
    material: String,
}

impl Analyser {
    fn new(entry: &Path) -> Result<Self> {
        let source = env::var_os("HOLBUILD_ANALYSER_SRC")
            .map_or_else(|| runtime::root().join("sml/analyser"), PathBuf::from);
        let source = std::path::absolute(source)?;
        let hashes = ANALYSER_SOURCES
            .iter()
            .map(|file| {
                let path = source.join(file);
                let hash = file_sha256(&path)
                    .with_context(|| format!("cannot read {}", path.display()))?;
                Ok(format!("{file}={hash}"))
            })
            .collect::<Result<Vec<String>>>()?;
        let source_hash = sha256_hex(hashes.join("\n"));
        let material =
            format!("{ANALYSER_FORMAT}\nprotocol={ANALYSER_PROTOCOL}\nsource_hash={source_hash}");
        let key = sha256_hex(&material);
        let bin = entry
            .join("analysers")
            .join(&key)
            .join("bin/holbuild-hol-analyser");
        Ok(Self {
            source,
            bin,
            key,
            material,
        })
    }

    fn dir(&self) -> &Path {
        self.bin
            .ancestors()
            .nth(2)
            .unwrap_or_else(|| unreachable!())
    }

    fn built(&self) -> bool {
        executable(&self.bin) && self.dir().join("build.ok").is_file()
    }

    fn build(&self, entry: &Entry) -> Result<()> {
        if self.built() {
            return Ok(());
        }
        fs::create_dir_all(self.dir().join("bin"))?;
        let polyc =
            env::var_os("HOLBUILD_POLYC").map_or_else(|| PathBuf::from("polyc"), PathBuf::from);
        entry.run(
            &polyc,
            vec![
                "-o".into(),
                self.bin.clone().into_os_string(),
                self.source
                    .join("holbuild-hol-analyser-script.sml")
                    .into_os_string(),
            ],
            &entry.holdir,
            vec![
                (
                    "HOLBUILD_HOLDIR".into(),
                    entry.holdir.clone().into_os_string(),
                ),
                (
                    "HOLBUILD_ANALYSER_SRC".into(),
                    self.source.clone().into_os_string(),
                ),
            ],
            None,
        )?;
        if !executable(&self.bin) {
            bail!(
                "analyser build did not produce executable: {}",
                self.bin.display()
            );
        }
        write_atomic(
            &self.dir().join("manifest"),
            &format!("{}\nkey={}\n", self.material, self.key),
        )?;
        write_atomic(&self.dir().join("build.ok"), "ok\n")?;
        Ok(())
    }
}

fn exact_key(holdir: &Path, kernel: Kernel) -> Result<String> {
    let hol = file_sha256(&holdir.join("bin/hol"))?;
    let state = file_sha256(&holdir.join("bin/hol.state"))?;
    Ok(sha256_hex(kv::render(&[
        "holbuild-toolchain-v1".to_owned(),
        format!("kernel_variant={}", kernel.name()),
        format!("hol={hol}"),
        format!("base_state={state}"),
    ])))
}

fn clean_status(holdir: &Path) -> Result<String> {
    let output = Command::new("git")
        .args(GIT_SAFETY)
        .env("GIT_OPTIONAL_LOCKS", "0")
        .arg("-C")
        .arg(holdir)
        .args(["status", "--porcelain", "--ignored=no"])
        .output()
        .context("cannot run git")?;
    if !output.status.success() {
        bail!(
            "command failed: git status --porcelain --ignored=no\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

pub(crate) fn hardened_git(home: &Path, protocol: &str) -> Command {
    let mut cmd = Command::new("git");
    cmd.env_clear()
        .envs(env::vars_os().filter(|(name, _)| {
            let name = name.to_string_lossy();
            matches!(
                name.as_ref(),
                "PATH" | "LANG" | "LC_ALL" | "SSL_CERT_FILE" | "SSL_CERT_DIR" | "CURL_CA_BUNDLE"
            ) || matches!(
                name.to_ascii_lowercase().as_str(),
                "http_proxy" | "https_proxy" | "all_proxy" | "no_proxy"
            )
        }))
        .env("HOME", home)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_ASKPASS", "/bin/false")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", protocol)
        .args([
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "gc.auto=0",
            "-c",
            "maintenance.auto=false",
        ]);
    cmd
}

fn executable(path: &Path) -> bool {
    path.is_file() && access(path, Access::EXEC_OK).is_ok()
}

fn first_line_is(path: &Path, expected: &str) -> bool {
    use std::io::{BufRead, BufReader};
    File::open(path).map(BufReader::new).is_ok_and(|mut file| {
        let mut line = String::new();
        file.read_line(&mut line).is_ok() && line == expected
    })
}

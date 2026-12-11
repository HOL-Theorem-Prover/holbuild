use std::env;
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use holbuild_core::{RecordLock, SpecToolchain, sha256_hex};

use super::reject;

const HOL: &str = "https://github.com/HOL-Theorem-Prover/HOL";
const HOL_GIT: &str = "https://github.com/HOL-Theorem-Prover/HOL.git";
const REPOSITORIES: &str = "HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES";

pub(super) fn require(toolchain: &SpecToolchain, cache: &Path) -> Result<()> {
    check_policy(toolchain, cache, &rules())
}

pub(crate) fn check_config() -> Result<()> {
    entries(&rules()).map(drop)
}

fn rules() -> String {
    env::var(REPOSITORIES)
        .unwrap_or_else(|_| format!("{HOL_GIT}=develop,master {HOL}=develop,master"))
}

fn entries(rules: &str) -> Result<Vec<TrustEntry<'_>>> {
    let entries = rules
        .split_whitespace()
        .map(TrustEntry::parse)
        .collect::<Result<Vec<_>>>()?;
    if entries.is_empty() {
        bail!("{REPOSITORIES} is empty");
    }
    Ok(entries)
}

fn check_policy(toolchain: &SpecToolchain, cache: &Path, rules: &str) -> Result<()> {
    let rev = &toolchain.rev;
    if rev.len() != 40
        || !rev
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        return Err(reject(format!(
            "git dependency rev must be a full 40-character lowercase hex commit: {rev}"
        )));
    }
    let entries = entries(rules)?;
    let git = &toolchain.git;
    if git.starts_with("https://")
        && !git.chars().any(|c| c.is_whitespace() || c.is_control())
        && entries
            .iter()
            .any(|entry| matches!(entry, TrustEntry::Https))
    {
        return Ok(());
    }
    for entry in entries {
        if let TrustEntry::Branches {
            repository,
            branches,
        } = entry
            && repository == git
        {
            return verify(cache, toolchain, &branches);
        }
    }
    Err(reject(format!(
        "exec-action HOL repository is not trusted by this worker: {}",
        safe_url(git)
    )))
}

enum TrustEntry<'a> {
    Https,
    Branches {
        repository: &'a str,
        branches: Vec<&'a str>,
    },
}

impl<'a> TrustEntry<'a> {
    fn parse(entry: &'a str) -> Result<Self> {
        if entry == "*" {
            return Ok(Self::Https);
        }
        if let Some((repository, refs)) = entry.rsplit_once('=')
            && (repository.starts_with("https://") || repository.starts_with('/'))
            && !repository.contains('\0')
            && refs.split(',').all(valid_branch)
        {
            return Ok(Self::Branches {
                repository,
                branches: refs.split(',').collect(),
            });
        }
        bail!("invalid {REPOSITORIES} entry")
    }
}

fn valid_branch(name: &str) -> bool {
    name.as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphanumeric)
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'/' | b'-'))
        && !name.starts_with("refs/")
        && !["..", "//", "/."].iter().any(|part| name.contains(part))
        && !["/", ".", ".lock"]
            .iter()
            .any(|ending| name.ends_with(ending))
}

fn verify(cache: &Path, toolchain: &SpecToolchain, branches: &[&str]) -> Result<()> {
    let graphs = cache.join("toolchain-trust");
    let graph = graphs.join(sha256_hex(&toolchain.git));
    let home = graph.join("home");
    if trusted(&graph, &home, &toolchain.rev, branches)? {
        return Ok(());
    }
    fs::create_dir_all(&graphs)?;
    let _lock = lock(&graph.with_extension("lock"))?;
    if trusted(&graph, &home, &toolchain.rev, branches)? {
        return Ok(());
    }
    if env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
        bail!("offline: cannot verify the HOL revision against trusted branches");
    }
    refresh(&graphs, &graph, &home, &toolchain.git, branches)?;
    if !trusted(&graph, &home, &toolchain.rev, branches)? {
        return Err(reject(format!(
            "HOL revision {} is not a commit on trusted branches: {}",
            toolchain.rev,
            branches.join(", ")
        )));
    }
    Ok(())
}

fn lock(path: &Path) -> Result<RecordLock> {
    let until = Instant::now() + Duration::from_secs(60);
    loop {
        if let Some(lock) = RecordLock::try_exclusive(path)? {
            return Ok(lock);
        }
        if Instant::now() >= until {
            bail!("could not acquire lock: {}", path.display());
        }
        thread::sleep(Duration::from_millis(100));
    }
}

fn trusted(graph: &Path, home: &Path, revision: &str, branches: &[&str]) -> Result<bool> {
    if !graph.join("HEAD").is_file() {
        return Ok(false);
    }
    let kind = git(home, "")
        .current_dir(graph)
        .args(["cat-file", "-t", revision])
        .output()?;
    if !kind.status.success() || !kind.stdout.starts_with(b"commit\n") {
        return Ok(false);
    }
    for branch in branches {
        let status = git(home, "")
            .current_dir(graph)
            .args([
                "merge-base",
                "--is-ancestor",
                revision,
                &format!("refs/heads/{branch}"),
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()?;
        if status.success() {
            return Ok(true);
        }
    }
    Ok(false)
}

fn refresh(
    graphs: &Path,
    graph: &Path,
    home: &Path,
    repository: &str,
    branches: &[&str],
) -> Result<()> {
    if !graph.join("HEAD").exists() {
        let temp = tempfile::tempdir_in(graphs)?;
        let initialized = git(home, "")
            .args(["init", "--bare", "--quiet", "--template="])
            .arg(temp.path())
            .output()?;
        if !initialized.status.success() {
            bail!(
                "cannot initialize HOL trust graph: {}",
                String::from_utf8_lossy(&initialized.stderr).trim_end()
            );
        }
        fs::rename(temp.path(), graph)?;
    }
    let mut fetch = git(home, "https:file");
    fetch.current_dir(graph).args([
        "fetch",
        "--quiet",
        "--atomic",
        "--no-tags",
        "--no-recurse-submodules",
        "--no-write-fetch-head",
        "--update-head-ok",
    ]);
    if repository.starts_with("https://") {
        fetch.arg("--filter=tree:0");
    }
    let fetched = fetch
        .args(["--", repository])
        .args(
            branches
                .iter()
                .map(|branch| format!("+refs/heads/{branch}:refs/heads/{branch}")),
        )
        .output()?;
    if !fetched.status.success() {
        let url = safe_url(repository);
        if url == repository {
            bail!(
                "cannot fetch trusted HOL branches: {}",
                String::from_utf8_lossy(&fetched.stderr).trim_end()
            );
        }
        bail!("cannot fetch trusted HOL branches from {url}");
    }
    Ok(())
}

fn safe_url(repository: &str) -> String {
    if let Some(rest) = repository.strip_prefix("https://") {
        let host_end = rest.find('/').unwrap_or(rest.len());
        if let Some((_, clean)) = rest[..host_end].rsplit_once('@') {
            return format!("https://{clean}{}", &rest[host_end..]);
        }
    }
    repository.to_owned()
}

fn git(home: &Path, protocol: &str) -> Command {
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

#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Result, bail};
use holbuild_core::{RecordLock, file_sha256, sha256_hex};

use super::{Entry, Kernel, TheoryToolchain, clean_status, hardened_git, source_manifest};
use crate::files::{remove_obsolete_lock_dir, test_signal, write_atomic};
use crate::kv;
use crate::project::{GitDependency, display_git, offline, require_online};

pub(super) struct BuildLock {
    _lock: RecordLock,
    owner: PathBuf,
}

impl BuildLock {
    pub(super) fn acquire(path: &Path) -> Result<Self> {
        remove_obsolete_lock_dir(path, "HOL toolchain")?;
        let owner = path.with_extension("lock.owner");
        let lock = if let Some(lock) = RecordLock::try_exclusive(path)? {
            lock
        } else {
            test_signal("HOLBUILD_TEST_TOOLCHAIN_LOCK_WAITING")?;
            Self::wait(path, &owner)?
        };
        Self::record_owner(owner, lock)
    }

    pub(super) fn try_acquire(path: &Path) -> Result<Option<Self>> {
        remove_obsolete_lock_dir(path, "HOL toolchain")?;
        RecordLock::try_exclusive(path)?
            .map(|lock| Self::record_owner(path.with_extension("lock.owner"), lock))
            .transpose()
    }

    fn record_owner(owner: PathBuf, lock: RecordLock) -> Result<Self> {
        let host = fs::read_to_string("/proc/sys/kernel/hostname")
            .unwrap_or_else(|_| "unknown".to_owned());
        let started = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default();
        write_atomic(
            &owner,
            &format!(
                "holbuild-hol-toolchain-lock-v1\ncommand=bootstrap HOL toolchain\npid={}\ncwd={}\nhost={}\nstarted={:.3}\n",
                std::process::id(),
                env::current_dir()?.display(),
                host.trim(),
                started.as_secs_f64()
            ),
        )?;
        Ok(Self { _lock: lock, owner })
    }

    fn wait(path: &Path, owner: &Path) -> Result<RecordLock> {
        let start = Instant::now();
        let mut next_report = start;
        loop {
            let now = Instant::now();
            if now >= next_report {
                let record = fs::read_to_string(owner).unwrap_or_default();
                let field = |key| kv::find(&record, key).unwrap_or("unknown");
                eprintln!(
                    "holbuild: waiting {}s for HOL toolchain lock held by pid={} host={} command={}\n  lock: {}",
                    start.elapsed().as_secs(),
                    field("pid"),
                    field("host"),
                    field("command"),
                    path.display()
                );
                next_report = now + Duration::from_secs(30);
            }
            thread::sleep(Duration::from_secs(1));
            if let Some(lock) = RecordLock::try_exclusive(path)? {
                return Ok(lock);
            }
        }
    }
}

impl Drop for BuildLock {
    fn drop(&mut self) {
        fs::remove_file(&self.owner).ok();
    }
}

impl Entry {
    pub(super) fn build_entry(
        &self,
        hol: &GitDependency,
        jobs: Option<usize>,
    ) -> Result<TheoryToolchain> {
        require_online(&format!("build HOL toolchain {}", hol.rev))?;
        if self.dir.exists() {
            fs::remove_dir_all(&self.dir)?;
        }
        fs::create_dir_all(&self.dir)?;
        let result = self.bootstrap(hol, jobs);
        if result.is_err() {
            fs::remove_dir_all(&self.dir)?;
        }
        result
    }

    fn bootstrap(&self, hol: &GitDependency, jobs: Option<usize>) -> Result<TheoryToolchain> {
        if self.environment.is_some() {
            self.checkout_worker(hol)?;
        } else {
            self.checkout(hol)?;
        }
        let mut sources = BTreeMap::new();
        hash_sources(&self.holdir, Path::new(""), &mut sources)?;
        let mut source_material = Vec::new();
        for (path, hash) in sources {
            source_material.extend(path.into_encoded_bytes());
            source_material.push(b'\t');
            source_material.extend(hash);
            source_material.push(b'\n');
        }
        let hol_source = sha256_hex(source_material);
        let git_dir = self.holdir.join(".git");
        let git_aside = self.dir.join(".git-bootstrap");
        if self.environment.is_some() {
            fs::rename(&git_dir, &git_aside)?;
        }
        self.configure_and_compile(jobs)?;
        if self.environment.is_some() {
            crate::exec_action::remove_worker_tree(&git_dir)?;
            fs::rename(git_aside, git_dir)?;
        }
        source_manifest::generate(self)?;
        let status = clean_status(&self.holdir)?;
        if !status.is_empty() {
            bail!(
                "HOL build left dirty checkout: {}\n{status}",
                self.holdir.display()
            );
        }
        let material = format!(
            "holbuild-theory-toolchain-v1\nhol_source={hol_source}\nbuild_args={}\nkernel_variant={}\npoly={}\n",
            self.kernel.build_args(),
            self.kernel.name(),
            self.poly.release()
        );
        let key = sha256_hex(&material);
        write_atomic(
            &self.dir.join("manifest"),
            &format!("{}\nkey={}\n", self.material, sha256_hex(&self.material)),
        )?;
        write_atomic(
            &self.dir.join("theory-toolchain"),
            &format!("{material}key={key}\n"),
        )?;
        write_atomic(&self.dir.join("build.ok"), "ok\n")?;
        Ok(TheoryToolchain { key, hol_source })
    }

    fn configure_and_compile(&self, jobs: Option<usize>) -> Result<()> {
        self.run(
            &self.poly.command,
            ["--script", "tools/smart-configure.sml"]
                .map(OsString::from)
                .to_vec(),
            &self.holdir,
            Vec::new(),
            None,
        )?;
        let mut args = Vec::new();
        if let Some(jobs) = jobs {
            args.extend(["-j".into(), jobs.to_string().into()]);
        }
        args.push("--no-helpdocs".into());
        if self.holdir.join(source_manifest::SEQUENCE).is_file() {
            args.push(format!("--seq={}", source_manifest::SEQUENCE).into());
        } else {
            eprintln!(
                "holbuild: warning: selected HOL revision does not provide {}; falling back to full HOL build",
                source_manifest::SEQUENCE
            );
        }
        if matches!(self.kernel, Kernel::Tracing) {
            args.push("--trknl".into());
        }
        self.run(
            &self.holdir.join("bin/build"),
            args,
            &self.holdir,
            Vec::new(),
            None,
        )?;
        if !self.built() {
            bail!(
                "HOL build did not produce bin/hol, bin/Holmake, bin/build, and bin/hol.state in {}",
                self.holdir.display()
            );
        }
        Ok(())
    }

    fn checkout_worker(&self, hol: &GitDependency) -> Result<()> {
        let display = display_git(&hol.git);
        let git = |cwd: &Path| {
            let mut command = hardened_git(Path::new("/nonexistent"), "https:file");
            command.current_dir(cwd);
            command
        };
        let checked = |output: std::process::Output| {
            if output.status.success() {
                return Ok(output.stdout);
            }
            if display != hol.git {
                bail!("could not fetch HOL {} from {display}", hol.rev);
            }
            bail!(
                "could not fetch HOL {} from {display}:\n{}",
                hol.rev,
                String::from_utf8_lossy(&output.stderr)
            )
        };
        checked(
            git(&self.dir)
                .args([
                    "clone",
                    "--quiet",
                    "--no-checkout",
                    "--no-hardlinks",
                    "--no-recurse-submodules",
                    "--",
                    &hol.git,
                ])
                .arg(&self.holdir)
                .output()?,
        )?;
        let git = || git(&self.holdir);
        let commit = format!("{}^{{commit}}", hol.rev);
        if !git()
            .args(["cat-file", "-e", &commit])
            .output()?
            .status
            .success()
        {
            checked(
                git()
                    .args([
                        "fetch",
                        "--quiet",
                        "--no-tags",
                        "--no-recurse-submodules",
                        "--",
                        "origin",
                        &hol.rev,
                    ])
                    .output()?,
            )?;
        }
        checked(
            git()
                .args(["checkout", "--quiet", "--detach", &hol.rev])
                .output()?,
        )?;
        let head = checked(
            git()
                .args(["rev-parse", "--verify", "HEAD^{commit}"])
                .output()?,
        )?;
        if String::from_utf8_lossy(&head).trim() != hol.rev {
            bail!(
                "HOL checkout is not commit {}: {}",
                hol.rev,
                self.holdir.display()
            );
        }
        checked(git().args(["update-index", "-q", "--refresh"]).output()?)?;
        Ok(())
    }

    fn checkout(&self, hol: &GitDependency) -> Result<()> {
        let display = display_git(&hol.git);
        let cred = display != hol.git;
        let run = |cwd: &Path, operation: &str, args: Vec<OsString>| {
            let redacted =
                cred.then(|| format!("could not {operation} HOL {} from {display}", hol.rev));
            self.run(Path::new("git"), args, cwd, Vec::new(), redacted.as_deref())
        };
        run(
            &self.dir,
            "clone",
            vec![
                "clone".into(),
                "--".into(),
                hol.git.clone().into(),
                self.holdir.clone().into_os_string(),
            ],
        )?;
        let commit = format!("{}^{{commit}}", hol.rev);
        let mut inspect = std::process::Command::new("git");
        inspect
            .current_dir(&self.holdir)
            .args(["cat-file", "-e", &commit]);
        if offline() {
            inspect.env("GIT_ALLOW_PROTOCOL", "");
        }
        if !inspect.output()?.status.success() {
            run(
                &self.holdir,
                "fetch",
                vec!["fetch".into(), "origin".into(), hol.rev.clone().into()],
            )?;
        }
        run(
            &self.holdir,
            "checkout",
            vec!["checkout".into(), "--detach".into(), hol.rev.clone().into()],
        )?;
        Ok(())
    }
}

fn hash_sources(hol: &Path, dir: &Path, sources: &mut BTreeMap<OsString, Vec<u8>>) -> Result<()> {
    for entry in fs::read_dir(hol.join(dir))? {
        let entry = entry?;
        let name = entry.file_name();
        if name == ".git" {
            continue;
        }
        let relative = dir.join(name);
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_dir() {
            hash_sources(hol, &relative, sources)?;
            continue;
        }
        let hash = if kind.is_symlink() {
            let target = fs::read_link(path)?;
            [b"symlink:", target.as_os_str().as_encoded_bytes()].concat()
        } else {
            file_sha256(&path)?.into_bytes()
        };
        sources.insert(relative.into_os_string(), hash);
    }
    Ok(())
}

use std::env;
use std::ffi::OsStr;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use anyhow::{Result, bail};
use holbuild_core::sha256_hex;

use crate::files::{children, read_optional, remove_if_present, write_atomic};

use super::format::{Record, VERSION};

const KEPT_RECORDS: usize = 4;
const EXECUTION_ENV: [&str; 19] = [
    "HOLBUILD_TIMING_",
    "HOLBUILD_COMMAND_RECORD",
    "HOLBUILD_PLAN_RECORD=",
    "HOLBUILD_KEEP_BATCH_ON_INTERRUPT=",
    "HOLBUILD_REMOTE_CACHE_URL=",
    "HOLBUILD_REMOTE_CACHE_CURL_CONFIG=",
    "HOLBUILD_REMOTE_CACHE_PREFERRED_URLS=",
    "HOLBUILD_REMOTE_CACHE_ALLOWED_URLS=",
    "HOLBUILD_REMOTE_CACHE_DISCOVERY_URL=",
    "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG=",
    "HOLBUILD_REMOTE_EXEC_CURL_CONFIG=",
    "HOLBUILD_COOPERATE_DIR=",
    "HOLBUILD_COOPERATE_LOCK_TIMEOUT=",
    "HOLBUILD_AUTO_GC=",
    "HOLBUILD_STATUS=",
    "HOLBUILD_CACHE_TRACE=",
    "HOLBUILD_ECHO_CHILD_LOGS=",
    "HOLBUILD_TEST_RESUBMIT_",
    "HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE=",
];

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Mode {
    On,
    Off,
    Check,
}

impl Mode {
    pub(super) fn read() -> Result<Self> {
        match env::var("HOLBUILD_PLAN_RECORD").as_deref() {
            Ok("on" | "") | Err(_) => Ok(Self::On),
            Ok("off") => Ok(Self::Off),
            Ok("check") => Ok(Self::Check),
            Ok(other) => bail!("HOLBUILD_PLAN_RECORD must be on, off or check, not {other}"),
        }
    }
}

pub(super) struct Storage {
    dir: PathBuf,
    prefix: String,
    pub(super) fingerprint: String,
}

impl Storage {
    pub(super) fn new(holbuild: &Path, inputs: &[String], targets: &[String]) -> Result<Self> {
        let cwd = env::current_dir()?;
        let mut settings = vec![
            VERSION.to_owned(),
            "source-catalogue=1".to_owned(),
            env!("CARGO_PKG_VERSION").to_owned(),
            cwd.to_string_lossy().into_owned(),
        ];
        settings.extend(inputs.iter().cloned());
        let mut environment = env::vars_os()
            .filter_map(|(name, value)| {
                let name = name.to_string_lossy();
                name.starts_with("HOLBUILD_")
                    .then(|| format!("{name}={}", value.to_string_lossy()))
            })
            .filter(|entry| !EXECUTION_ENV.iter().any(|prefix| entry.starts_with(prefix)))
            .collect::<Vec<_>>();
        environment.sort();
        append_list(&mut settings, "env", environment);
        let mut args = Vec::new();
        append_list(
            &mut args,
            "targets",
            targets.iter().map(|arg| argument(&cwd, arg)),
        );
        let prefix = format!("{}-", digest(settings));
        let fingerprint = format!("{prefix}{}", digest(args));
        Ok(Self {
            dir: holbuild.join("plan"),
            prefix,
            fingerprint,
        })
    }

    pub(super) fn read(path: &Path) -> Result<Option<Record>> {
        let Some(body) = read_optional(path)? else {
            return Ok(None);
        };
        let record = Record::read(&body)
            .map_err(|error| anyhow::anyhow!("malformed plan record: {error}"))?;
        if path.file_name() != Some(OsStr::new(&record.fingerprint)) {
            bail!("plan record names other inputs");
        }
        Ok(Some(record))
    }

    pub(super) fn own(&self) -> PathBuf {
        self.dir.join(&self.fingerprint)
    }

    pub(super) fn siblings(&self) -> Vec<PathBuf> {
        self.newest()
            .into_iter()
            .filter(|path| {
                path.file_name()
                    .and_then(OsStr::to_str)
                    .is_some_and(|name| name.starts_with(&self.prefix) && name != self.fingerprint)
            })
            .collect()
    }

    pub(super) fn write(&self, record: &Record) -> Result<()> {
        let body = record.render()?;
        let path = self.own();
        write_atomic(&path, &body)
            .map_err(|_| anyhow::anyhow!("cannot write {}", path.display()))?;
        for old in self.newest().into_iter().skip(KEPT_RECORDS) {
            remove_if_present(&old).ok();
        }
        Ok(())
    }

    fn newest(&self) -> Vec<PathBuf> {
        let mut records: Vec<_> = children(&self.dir)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|entry| {
                let text = entry.file_name()?.to_str()?;
                let (inputs, targets) = text.split_once('-')?;
                if ![inputs, targets].into_iter().all(|hash| {
                    hash.len() == 64
                        && hash
                            .bytes()
                            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
                }) {
                    return None;
                }
                let modified = fs::symlink_metadata(&entry)
                    .ok()?
                    .modified()
                    .unwrap_or(SystemTime::UNIX_EPOCH);
                Some((modified, entry))
            })
            .collect();
        records.sort_unstable_by(|a, b| b.cmp(a));
        records.into_iter().map(|(_, path)| path).collect()
    }
}

fn argument(cwd: &Path, arg: &str) -> String {
    if let Ok(real) = cwd.join(arg).canonicalize()
        && real != Path::new(arg)
    {
        return format!("{arg}\x01{}", real.display());
    }
    arg.to_owned()
}

fn append_list(values: &mut Vec<String>, tag: &str, list: impl IntoIterator<Item = String>) {
    let list: Vec<_> = list.into_iter().collect();
    values.push(tag.to_owned());
    values.push(list.len().to_string());
    values.extend(list);
}

fn digest(values: Vec<String>) -> String {
    let mut framing = String::new();
    for value in values {
        write!(framing, "{}:{value}", value.len()).ok();
    }
    sha256_hex(framing)
}

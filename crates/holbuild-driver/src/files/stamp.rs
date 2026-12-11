use std::fs;
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;
use std::time::{Duration, SystemTime};

use anyhow::{Result, bail};

const SECOND: i128 = 1_000_000_000;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Stamp {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
}

impl Stamp {
    pub(crate) fn read(path: &Path) -> std::io::Result<Self> {
        let stat = fs::metadata(path)?;
        Ok(Self {
            dev: stat.dev(),
            ino: stat.ino(),
            size: stat.size(),
            mtime_ns: nanos(stat.mtime(), stat.mtime_nsec()),
            ctime_ns: nanos(stat.ctime(), stat.ctime_nsec()),
        })
    }

    pub(crate) fn size(self) -> u64 {
        self.size
    }

    pub(crate) fn render(self) -> String {
        format!(
            "{:X}\x03{:X}\x03{}\x03{}\x03{}",
            self.dev, self.ino, self.size, self.mtime_ns, self.ctime_ns
        )
    }

    pub(crate) fn parse(text: &str) -> Result<Self> {
        let fields = text.split('\x03').collect::<Vec<_>>();
        let [dev, ino, size, mtime_ns, ctime_ns] = fields.as_slice() else {
            bail!("stamp");
        };
        Ok(Self {
            dev: u64::from_str_radix(dev, 16)?,
            ino: u64::from_str_radix(ino, 16)?,
            size: size.parse()?,
            mtime_ns: mtime_ns.replace('~', "-").parse()?,
            ctime_ns: ctime_ns.replace('~', "-").parse()?,
        })
    }

    pub(crate) fn racy_at(self, started_ns: i128) -> bool {
        self.mtime_ns.max(self.ctime_ns) >= started_ns - SECOND
    }
}

fn nanos(seconds: i64, subseconds: i64) -> i128 {
    i128::from(seconds) * SECOND + i128::from(subseconds)
}

pub(crate) fn now() -> i128 {
    let time = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap_or(Duration::ZERO);
    i128::from(time.as_secs()) * SECOND + i128::from(time.subsec_nanos())
}

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Stamped {
    pub(crate) stamp: Stamp,
    pub(crate) racy: bool,
}

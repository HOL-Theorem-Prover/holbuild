use std::fs::{File, symlink_metadata};
use std::io::{self, Write as _};
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;

use rustix::fs::{FlockOperation, Mode, OFlags, fcntl_lock, open};
use rustix::io::Errno;

/// A whole-file POSIX `fcntl` lock, compatible with the SML cache and project locks.
pub struct RecordLock(File);

impl RecordLock {
    /// Takes the lock without waiting, creating the file if needed.
    /// `None` when another process holds it.
    ///
    /// # Errors
    /// Fails if the file cannot be opened or locked for another reason.
    pub fn try_exclusive(path: &Path) -> io::Result<Option<Self>> {
        Self::acquire(
            path,
            OFlags::CREATE,
            FlockOperation::NonBlockingLockExclusive,
        )
    }

    /// # Errors
    /// Fails if the existing lock file cannot be opened or locked.
    pub fn try_existing(path: &Path) -> io::Result<Option<Self>> {
        Self::acquire(
            path,
            OFlags::empty(),
            FlockOperation::NonBlockingLockExclusive,
        )
    }

    /// # Errors
    /// Fails if the file cannot be created or locked.
    pub fn exclusive(path: &Path) -> io::Result<Self> {
        Self::blocking(path, FlockOperation::LockExclusive)
    }

    /// # Errors
    /// Fails if the file cannot be created or locked.
    pub fn shared(path: &Path) -> io::Result<Self> {
        Self::blocking(path, FlockOperation::LockShared)
    }

    fn blocking(path: &Path, operation: FlockOperation) -> io::Result<Self> {
        Self::acquire(path, OFlags::CREATE, operation)?
            .ok_or_else(|| io::Error::other("could not acquire lock"))
    }

    fn acquire(path: &Path, flags: OFlags, operation: FlockOperation) -> io::Result<Option<Self>> {
        let file = File::from(open(
            path,
            OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW | flags,
            Mode::RUSR | Mode::WUSR,
        )?);
        loop {
            match fcntl_lock(&file, operation) {
                Ok(()) => return Ok(Some(Self(file))),
                Err(Errno::INTR) => {}
                Err(Errno::AGAIN | Errno::ACCESS) => return Ok(None),
                Err(error) => return Err(error.into()),
            }
        }
    }

    /// Checks a removable lock is still the file found by subsequent openers.
    #[must_use]
    pub fn at_path(&self, path: &Path) -> bool {
        let Ok(held) = self.0.metadata() else {
            return false;
        };
        symlink_metadata(path)
            .is_ok_and(|named| held.dev() == named.dev() && held.ino() == named.ino())
    }

    /// Sets the content of the same inode while this lock is held.
    ///
    /// # Errors
    /// The write or truncate failed.
    pub fn write_marker(&mut self, text: &str) -> io::Result<()> {
        self.0.set_len(0)?;
        std::io::Seek::rewind(&mut self.0)?;
        self.0.write_all(text.as_bytes())
    }

    /// # Errors
    /// The lock inode cannot be read.
    pub fn has_marker(&self) -> io::Result<bool> {
        Ok(self.0.metadata()?.len() > 0)
    }

    /// Releases the lock before the file is closed.
    pub fn unlock(&self) {
        fcntl_lock(&self.0, FlockOperation::NonBlockingUnlock).ok();
    }
}

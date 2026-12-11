use std::fs::{File, OpenOptions};
use std::io;
use std::path::Path;

use rustix::fs::{FlockOperation, fcntl_lock};
use rustix::io::Errno;

/// A whole-file POSIX `fcntl` write lock, the kind older holbuild releases
/// take on the same files.
pub struct RecordLock(File);

impl RecordLock {
    /// Takes the lock without waiting, creating the file if needed.
    /// `None` when another process holds it.
    ///
    /// # Errors
    /// Fails if the file cannot be opened or locked for another reason.
    pub fn try_exclusive(path: &Path) -> io::Result<Option<Self>> {
        let file = Self::open(path)?;
        match fcntl_lock(&file, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => Ok(Some(Self(file))),
            Err(Errno::AGAIN | Errno::ACCESS) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    /// Takes a shared whole-file lock, waiting for an exclusive holder.
    ///
    /// # Errors
    /// Fails if the file cannot be opened or locked.
    pub fn shared(path: &Path) -> io::Result<Self> {
        Self::acquire(path, FlockOperation::LockShared)
    }

    /// Takes an exclusive whole-file lock, waiting for existing holders.
    ///
    /// # Errors
    /// Fails if the file cannot be opened or locked.
    pub fn exclusive(path: &Path) -> io::Result<Self> {
        Self::acquire(path, FlockOperation::LockExclusive)
    }

    fn acquire(path: &Path, operation: FlockOperation) -> io::Result<Self> {
        let file = Self::open(path)?;
        fcntl_lock(&file, operation)?;
        Ok(Self(file))
    }

    fn open(path: &Path) -> io::Result<File> {
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)
    }

    /// Releases the lock before the file is closed.
    pub fn unlock(&self) {
        fcntl_lock(&self.0, FlockOperation::NonBlockingUnlock).ok();
    }
}

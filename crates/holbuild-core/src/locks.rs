use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, PoisonError};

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
        let file = open_lock(path)?;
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
        let file = open_lock(path)?;
        fcntl_lock(&file, operation)?;
        Ok(Self(file))
    }

    /// Releases the lock before the file is closed.
    pub fn unlock(&self) {
        fcntl_lock(&self.0, FlockOperation::NonBlockingUnlock).ok();
    }
}

static LEASES: Mutex<BTreeMap<PathBuf, State>> = Mutex::new(BTreeMap::new());
static CHANGED: Condvar = Condvar::new();

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Shared,
    Exclusive,
}

enum State {
    Acquiring,
    Held {
        // Closing any descriptor for this inode would release the process's locks.
        _file: File,
        mode: Mode,
        holders: usize,
    },
}

enum Reservation {
    Existing(FamilyLease),
    Busy,
    Open,
}

/// A refcounted POSIX lease on a checkpoint-store family.
pub struct FamilyLease {
    path: PathBuf,
}

impl FamilyLease {
    /// Waits until a shared lease is available.
    ///
    /// # Errors
    /// Fails if the lease file cannot be opened, checked or locked.
    pub fn shared(path: &Path) -> io::Result<Self> {
        Self::acquire(path, Mode::Shared)?
            .ok_or_else(|| io::Error::other("could not acquire a shared checkpoint store lease"))
    }

    /// Takes an exclusive lease only if no process holds a lease on the family.
    ///
    /// # Errors
    /// Fails if the lease file cannot be opened, checked or locked.
    pub fn try_exclusive(path: &Path) -> io::Result<Option<Self>> {
        Self::acquire(path, Mode::Exclusive)
    }

    fn acquire(path: &Path, mode: Mode) -> io::Result<Option<Self>> {
        let path = fs::canonicalize(
            path.parent()
                .filter(|dir| !dir.as_os_str().is_empty())
                .unwrap_or(Path::new(".")),
        )?
        .join(
            path.file_name()
                .ok_or_else(|| io::Error::other("missing checkpoint lease file name"))?,
        );
        match Self::reserve_local(&path, mode) {
            Reservation::Existing(lease) => return Ok(Some(lease)),
            Reservation::Busy => return Ok(None),
            Reservation::Open => (),
        }
        let file = open_current(&path, mode);
        let mut leases = LEASES.lock().unwrap_or_else(PoisonError::into_inner);
        let lease = match file {
            Ok(Some(file)) => {
                leases.insert(
                    path.clone(),
                    State::Held {
                        _file: file,
                        mode,
                        holders: 1,
                    },
                );
                Ok(Some(Self { path }))
            }
            result => {
                leases.remove(&path);
                result.map(|_| None)
            }
        };
        CHANGED.notify_all();
        lease
    }

    fn reserve_local(path: &Path, mode: Mode) -> Reservation {
        let mut leases = LEASES.lock().unwrap_or_else(PoisonError::into_inner);
        loop {
            match leases.get_mut(path) {
                Some(State::Held {
                    mode: Mode::Shared,
                    holders,
                    ..
                }) if mode == Mode::Shared => {
                    *holders += 1;
                    return Reservation::Existing(Self {
                        path: path.to_owned(),
                    });
                }
                Some(_) if mode == Mode::Exclusive => return Reservation::Busy,
                Some(_) => {
                    leases = CHANGED.wait(leases).unwrap_or_else(PoisonError::into_inner);
                }
                None => {
                    leases.insert(path.to_owned(), State::Acquiring);
                    return Reservation::Open;
                }
            }
        }
    }
}

impl Drop for FamilyLease {
    fn drop(&mut self) {
        let mut leases = LEASES.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(State::Held { holders, .. }) = leases.get_mut(&self.path) {
            *holders -= 1;
            if *holders == 0 {
                leases.remove(&self.path);
                CHANGED.notify_all();
            }
        }
    }
}

fn open_current(path: &Path, mode: Mode) -> io::Result<Option<File>> {
    let operation = match mode {
        Mode::Shared => FlockOperation::LockShared,
        Mode::Exclusive => FlockOperation::NonBlockingLockExclusive,
    };
    loop {
        let file = open_lock(path)?;
        match fcntl_lock(&file, operation) {
            Ok(()) => (),
            Err(Errno::INTR) => continue,
            Err(Errno::AGAIN | Errno::ACCESS) if mode == Mode::Exclusive => return Ok(None),
            Err(error) => return Err(error.into()),
        }
        let held = file.metadata()?;
        match path.metadata() {
            Ok(named) if (held.dev(), held.ino()) == (named.dev(), named.ino()) => {
                return Ok(Some(file));
            }
            Ok(_) => (),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error),
        }
    }
}

fn open_lock(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
}

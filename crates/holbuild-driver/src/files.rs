use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};

/// Replaces PATH with TEXT so readers see the old or the new file whole.
pub(crate) fn write_atomic(path: &Path, text: &str) -> io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(text.as_bytes())?;
    file.persist(path)?;
    Ok(())
}

pub(crate) fn children(dir: &Path) -> io::Result<Vec<PathBuf>> {
    match fs::symlink_metadata(dir) {
        Ok(metadata) if metadata.is_dir() => fs::read_dir(dir)?
            .map(|entry| entry.map(|entry| entry.path()))
            .collect(),
        Ok(_) => Ok(Vec::new()),
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
            ) =>
        {
            Ok(Vec::new())
        }
        Err(error) => Err(error),
    }
}

pub(crate) fn copy_atomic(from: &Path, to: &Path) -> io::Result<()> {
    let directory = to.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(directory)?;
    let mut temporary = tempfile::NamedTempFile::new_in(directory)?;
    io::copy(&mut fs::File::open(from)?, &mut temporary)?;
    temporary.persist(to)?;
    Ok(())
}

pub(crate) fn remove_obsolete_lock_dir(path: &Path, kind: &str) -> io::Result<()> {
    if fs::symlink_metadata(path).is_ok_and(|info| info.is_dir()) {
        match fs::remove_dir_all(path) {
            Ok(()) => eprintln!(
                "holbuild: warning: removing obsolete directory {kind} lock: {}",
                path.display()
            ),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                ) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

pub(crate) fn remove_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

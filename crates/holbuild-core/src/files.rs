use std::fs;
use std::io::{self, Write as _};
use std::path::Path;

/// Replaces a file atomically so concurrent readers see a complete version.
///
/// # Errors
/// Returns an error if the directory or replacement file cannot be written.
pub fn write_atomic(path: &Path, contents: &(impl AsRef<[u8]> + ?Sized)) -> io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(contents.as_ref())?;
    file.persist(path)?;
    Ok(())
}

/// Remove a file, accepting an absent path.
///
/// # Errors
/// Returns any removal error other than a missing file.
pub fn remove_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

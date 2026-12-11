mod stamp;

pub(crate) use stamp::{Stamp, Stamped, now as start_observations};

use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};

pub(crate) fn readable(path: &Path) -> bool {
    rustix::fs::access(path, rustix::fs::Access::READ_OK).is_ok()
}

/// Replaces a file atomically so concurrent readers see a complete version.
pub(crate) fn write_atomic(path: &Path, contents: &(impl AsRef<[u8]> + ?Sized)) -> io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(contents.as_ref())?;
    file.persist(path)?;
    Ok(())
}

pub(crate) fn read_optional(path: &Path) -> io::Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(Some(text)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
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

pub(crate) fn test_signal(variable: &str) -> io::Result<()> {
    if let Some(path) = std::env::var_os(variable) {
        fs::write(path, "observed\n")?;
    }
    if let Some(path) = std::env::var_os(format!("{variable}_GATE")) {
        fs::read(path)?;
    }
    Ok(())
}

pub(crate) fn remove_tree(path: &Path) -> anyhow::Result<()> {
    if ["", ".", "/"]
        .into_iter()
        .any(|unsafe_path| path.as_os_str() == unsafe_path)
    {
        anyhow::bail!("refusing to remove unsafe path: {}", path.display());
    }
    let removed = match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) => Err(error),
    };
    match removed {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => {
            Err(anyhow::Error::new(error)
                .context(format!("failed to remove path: {}", path.display())))
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    use std::path::Path;

    use super::remove_tree;

    #[test]
    fn removes_literal_paths_without_following_symlinks() {
        let tmp = tempfile::tempdir().unwrap();
        let outside = tmp.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("kept"), b"keep\n").unwrap();
        let tree = tmp.path().join("stage dir $HOME 'q'");
        fs::create_dir_all(tree.join("a/b")).unwrap();
        fs::write(tree.join("a/b/file"), b"x\n").unwrap();
        symlink(&outside, tree.join("link-to-outside")).unwrap();
        let other = tmp.path().join("other;tree");
        fs::create_dir(&other).unwrap();
        fs::write(other.join("file"), b"y\n").unwrap();
        let missing = tmp.path().join("missing");
        let dangling = tmp.path().join("dangling");
        symlink(&missing, &dangling).unwrap();
        for path in [&tree, &other, &dangling, &missing] {
            remove_tree(path).unwrap();
            assert!(fs::symlink_metadata(path).is_err());
        }
        assert_eq!(fs::read(outside.join("kept")).unwrap(), b"keep\n");
    }

    #[test]
    fn rejects_unsafe_paths_and_reports_a_tree_left_in_place() {
        for unsafe_path in ["", ".", "/"] {
            let error = remove_tree(Path::new(unsafe_path)).unwrap_err();
            assert_eq!(
                error.to_string(),
                format!("refusing to remove unsafe path: {unsafe_path}")
            );
        }
        let tmp = tempfile::tempdir().unwrap();
        let strict = tmp.path().join("strict");
        let stuck = tmp.path().join("stuck");
        let readonly = stuck.join("ro");
        fs::create_dir_all(strict.join("a")).unwrap();
        fs::create_dir_all(&readonly).unwrap();
        fs::write(strict.join("a/file"), b"z\n").unwrap();
        fs::write(readonly.join("file"), b"z\n").unwrap();
        fs::set_permissions(&readonly, fs::Permissions::from_mode(0o555)).unwrap();
        remove_tree(&strict).unwrap();
        assert!(!strict.exists());
        let result = remove_tree(&stuck);
        if rustix::process::geteuid().is_root() {
            result.unwrap();
            assert!(!stuck.exists());
        } else {
            assert_eq!(
                result.unwrap_err().to_string(),
                format!("failed to remove path: {}", stuck.display())
            );
            assert!(readonly.join("file").is_file());
            fs::set_permissions(&readonly, fs::Permissions::from_mode(0o755)).unwrap();
        }
    }
}

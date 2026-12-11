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

pub(crate) fn strip_userinfo(url: &str) -> String {
    if let Some((scheme, rest)) = url.split_once("://") {
        let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
        if let Some((_, host)) = rest[..authority_end].rsplit_once('@') {
            return format!("{scheme}://{host}{}", &rest[authority_end..]);
        }
    }
    url.to_owned()
}

pub(crate) fn copy_atomic(from: &Path, to: &Path) -> io::Result<()> {
    let directory = to.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(directory)?;
    let mut temporary = tempfile::NamedTempFile::new_in(directory)?;
    io::copy(&mut fs::File::open(from)?, &mut temporary)?;
    temporary.persist(to)?;
    Ok(())
}

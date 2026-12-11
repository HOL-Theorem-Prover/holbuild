use std::ffi::OsString;
use std::fmt;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read as _, Seek as _, SeekFrom};
use std::os::unix::ffi::OsStringExt as _;
use std::path::{Path, PathBuf};

type Unreadable = io::Error;

struct Reader {
    file: BufReader<File>,
    bytes: u64,
    header: Vec<u8>,
}

impl Reader {
    fn open(path: &Path) -> Result<Self, Unreadable> {
        let file = File::open(path)?;
        let bytes = file.metadata()?.len();
        let mut file = BufReader::new(file);
        let mut start = [0; 20];
        file.read_exact(&mut start)?;
        let size = match (&start[..8], word(&start, 8)) {
            (b"POLYSAVE", 2 | 4) => 88,
            (b"POLYSAVE", 5 | 6) | (b"POLYMODU", 4) => 104,
            (b"POLYMODU", 2) => 72,
            _ => return Err(unreadable("unsupported Poly/ML header")),
        };
        if word(&start, 12) != size {
            return Err(unreadable("unsupported Poly/ML header layout"));
        }
        let mut header = start.to_vec();
        header.resize(size as usize, 0);
        file.read_exact(&mut header[start.len()..])?;
        let reader = Self {
            file,
            bytes,
            header,
        };
        let descriptor_bytes =
            u64::from(word(&reader.header, 16)) * u64::from(word(&reader.header, 32));
        reader.check_range(offset(&reader.header, 24), descriptor_bytes)?;
        Ok(reader)
    }

    fn check_range(&self, start: u64, size: u64) -> Result<(), Unreadable> {
        if start > self.bytes || size > self.bytes - start {
            return Err(unreadable("truncated Poly/ML table"));
        }
        Ok(())
    }

    fn path_string(&mut self, table: u64, bytes: u64, entry: u32) -> Result<PathBuf, Unreadable> {
        self.check_range(table, bytes)?;
        let entry = u64::from(entry);
        if entry >= bytes {
            return Err(unreadable("invalid Poly/ML string table entry"));
        }
        self.file.seek(SeekFrom::Start(table + entry))?;
        let mut name = Vec::new();
        self.file
            .by_ref()
            .take(bytes - entry)
            .read_until(0, &mut name)?;
        if name.pop() != Some(0) {
            return Err(unreadable("unterminated Poly/ML path"));
        }
        Ok(OsString::from_vec(name).into())
    }
}

#[derive(Debug)]
pub(crate) struct MissingModule(PathBuf);

impl fmt::Display for MissingModule {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.display().fmt(f)
    }
}

impl std::error::Error for MissingModule {}

fn checked_module(path: PathBuf, id: &[u8]) -> Result<Reader, Unreadable> {
    let checked = Reader::open(&path).ok().filter(|module| {
        &module.header[..8] == b"POLYMODU"
            && word(&module.header, 8) == 4
            && module.header[36..44] == *id
    });
    checked.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, MissingModule(path)))
}

impl Reader {
    fn check_dependencies(&mut self) -> Result<(), Unreadable> {
        let table = offset(&self.header, 72);
        let count = u64::from(word(&self.header, 80));
        self.check_range(table, count * 12)?;
        for index in 0..count {
            self.file.seek(SeekFrom::Start(table + index * 12))?;
            let mut entry = [0; 12];
            self.file.read_exact(&mut entry)?;
            let name = self.path_string(
                offset(&self.header, 56),
                offset(&self.header, 64),
                word(&entry, 0),
            )?;
            checked_module(name, &entry[4..12])?;
        }
        Ok(())
    }
}

pub(crate) fn supports_module_heaps(path: &Path) -> Result<bool, Unreadable> {
    let reader = Reader::open(path)?;
    if &reader.header[..8] != b"POLYSAVE" {
        return Err(unreadable("file is not a Poly/ML state"));
    }
    Ok(word(&reader.header, 8) != 2)
}

pub(crate) fn has_external_modules(path: &Path) -> Result<bool, Unreadable> {
    let reader = Reader::open(path)?;
    if &reader.header[..8] != b"POLYSAVE" {
        return Err(unreadable("file is not a Poly/ML state"));
    }
    Ok(reader.header.len() == 104 && word(&reader.header, 96) != 0)
}

pub(crate) fn resume_parent(path: &Path) -> Result<Option<PathBuf>, Unreadable> {
    let mut reader = Reader::open(path)?;
    if &reader.header[..8] != b"POLYSAVE" {
        return Err(unreadable("file is not a Poly/ML state"));
    }
    if reader.header.len() == 104 {
        validate_modules(&mut reader)?;
    }
    let entry = word(&reader.header, 56);
    if entry == 0 {
        return Ok(None);
    }
    let table = offset(&reader.header, 40);
    let bytes = offset(&reader.header, 48);
    reader.path_string(table, bytes, entry).map(Some)
}

fn validate_modules(reader: &mut Reader) -> Result<(), Unreadable> {
    let mut position = offset(&reader.header, 88);
    let count = u64::from(word(&reader.header, 96));
    reader.check_range(position, count * 12)?;
    reader.file.seek(SeekFrom::Start(position))?;
    for _ in 0..count {
        let mut entry = [0; 12];
        reader.file.read_exact(&mut entry)?;
        let length = word(&entry, 8);
        position += 12;
        reader.check_range(position, u64::from(length))?;
        let mut name = vec![0; length as usize];
        reader.file.read_exact(&mut name)?;
        position += u64::from(length);
        checked_module(OsString::from_vec(name).into(), &entry[..8])?.check_dependencies()?;
    }
    Ok(())
}

fn word(bytes: &[u8], at: usize) -> u32 {
    u32::from_ne_bytes(bytes[at..at + 4].try_into().unwrap())
}

fn offset(bytes: &[u8], at: usize) -> u64 {
    u64::from_ne_bytes(bytes[at..at + 8].try_into().unwrap())
}

fn unreadable(message: &str) -> Unreadable {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use std::{fs, path::Path, process::Command};

    use super::{Reader, resume_parent, supports_module_heaps, word};

    fn poly(dir: &Path, text: &str) {
        fs::write(dir.join("save.sml"), text).unwrap();
        let result = Command::new("poly")
            .args(["--gcthreads=1", "--script", "save.sml"])
            .current_dir(dir)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}{}",
            String::from_utf8_lossy(&result.stdout),
            String::from_utf8_lossy(&result.stderr),
        );
    }

    #[test]
    fn reads_parent_and_rejects_truncated_state() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        poly(
            dir,
            r#"
          val _ = PolyML.SaveState.saveState (OS.FileSys.fullPath "." ^ "/base.save");
          val _ = PolyML.SaveState.saveChild ("child.save", 1);
        "#,
        );
        let base = dir.join("base.save");
        let child = dir.join("child.save");
        let header = Reader::open(&base).unwrap().header;
        let version = word(&header, 8);
        if let Ok(expected) = std::env::var("HOLBUILD_TEST_POLY_STATE_VERSION") {
            assert_eq!(version.to_string(), expected);
        }
        assert_eq!(supports_module_heaps(&base).unwrap(), version > 2);
        assert_eq!(resume_parent(&base).unwrap(), None);
        assert_eq!(resume_parent(&child).unwrap(), Some(base));
        let file = fs::OpenOptions::new().write(true).open(&child).unwrap();
        file.set_len(80).unwrap();
        assert!(resume_parent(&child).is_err());
    }

    #[test]
    fn reads_module_dependencies_and_rejects_missing_module() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        let version = Command::new("poly").arg("-v").output().unwrap();
        let version = String::from_utf8_lossy(&version.stdout);
        let team_runtime = version.contains("seq18");
        if team_runtime {
            poly(
                dir,
                r#"
              val root = OS.FileSys.fullPath ".";
              val _ = PolyML.SaveState.saveState (root ^ "/base.save");
              structure First = struct val n = 17 end;
              val first = root ^ "/first.pmo";
              val id = PolyML.SaveState.saveModule (first,
                {structs = ["First"], functors = [], sigs = [], onStartup = NONE});
              structure Second = struct val n = First.n + 1 end;
              val second = root ^ "/second.pmo";
              val _ = PolyML.SaveState.saveDependentModule (second,
                {structs = ["Second"], functors = [], sigs = [], onStartup = NONE}, [(id, first)]);
            "#,
            );
            poly(
                dir,
                r#"
              val root = OS.FileSys.fullPath ".";
              val _ = PolyML.SaveState.loadState (root ^ "/base.save");
              val _ = PolyML.SaveState.loadModule (root ^ "/second.pmo");
              val _ = PolyML.SaveState.saveChildWithModules ("child.save", 1);
            "#,
            );
            let state = dir.join("child.save");
            assert_eq!(word(&Reader::open(&state).unwrap().header, 8), 6);
            assert_eq!(resume_parent(&state).unwrap(), Some(dir.join("base.save")));
            fs::remove_file(dir.join("first.pmo")).unwrap();
            assert!(resume_parent(&state).is_err());
        } else {
            poly(
                dir,
                r#"
              structure First = struct val n = 17 end;
              val _ = PolyML.SaveState.saveModule ("first.pmo",
                {structs = ["First"], functors = [], sigs = [], onStartup = NONE});
            "#,
            );
        }
        let name = if team_runtime {
            "second.pmo"
        } else {
            "first.pmo"
        };
        let module = dir.join(name);
        let header = Reader::open(&module).unwrap().header;
        assert_eq!(&header[..8], b"POLYMODU");
        assert!(resume_parent(&module).is_err());
    }
}

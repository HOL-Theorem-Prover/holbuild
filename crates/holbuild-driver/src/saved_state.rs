use std::ffi::OsString;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read as _, Seek as _, SeekFrom};
use std::os::unix::ffi::OsStringExt as _;
use std::path::{Path, PathBuf};

type Unreadable = io::Error;
type ModuleId = [u8; 8];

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
            (b"POLYMODU", 2) => 64,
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

struct ModuleReference {
    id: ModuleId,
    path: PathBuf,
}

impl ModuleReference {
    fn matches(&self) -> Result<bool, Unreadable> {
        let mut module = Reader::open(&self.path)?;
        if &module.header[..8] != b"POLYMODU" || word(&module.header, 8) != 4 {
            return Ok(false);
        }
        let id = &module.header[36..44];
        if id != self.id {
            return Ok(false);
        }
        module.check_dependencies()
    }
}

impl Reader {
    fn check_dependencies(&mut self) -> Result<bool, Unreadable> {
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
            let dependency = Reader::open(&name)?;
            if &dependency.header[..8] != b"POLYMODU"
                || word(&dependency.header, 8) != 4
                || dependency.header[36..44] != entry[4..12]
            {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

pub(crate) fn supports_module_heaps(path: &Path) -> Result<bool, Unreadable> {
    let reader = Reader::open(path)?;
    if &reader.header[..8] != b"POLYSAVE" {
        return Err(unreadable("file is not a Poly/ML state"));
    }
    Ok(word(&reader.header, 8) != 2)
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
        let reference = ModuleReference {
            id: entry[..8].try_into().unwrap(),
            path: OsString::from_vec(name).into(),
        };
        if !reference.matches()? {
            return Err(unreadable("required Poly/ML module missing or changed"));
        }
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
    use std::{fs, process::Command};

    use super::{resume_parent, supports_module_heaps};

    #[test]
    fn reads_parent_and_rejects_truncated_state() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        fs::write(
            dir.join("save.sml"),
            r#"
          val _ = PolyML.SaveState.saveState "base.save";
          val _ = PolyML.SaveState.saveChild ("child.save", 1);
        "#,
        )
        .unwrap();
        let result = Command::new("poly")
            .args(["--gcthreads=1", "--script", "save.sml"])
            .current_dir(dir)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stdout)
        );
        let base = dir.join("base.save");
        let child = dir.join("child.save");
        assert!(supports_module_heaps(&base).is_ok());
        assert_eq!(resume_parent(&base).unwrap(), None);
        let parent = resume_parent(&child).unwrap().unwrap();
        assert_eq!(parent.file_name(), base.file_name());
        let file = fs::OpenOptions::new().write(true).open(child).unwrap();
        file.set_len(80).unwrap();
        assert!(resume_parent(&dir.join("child.save")).is_err());
    }
}

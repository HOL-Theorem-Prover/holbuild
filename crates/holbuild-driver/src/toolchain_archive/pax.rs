use std::fs::{self, File};
use std::io::{self, Seek, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use tar::{Builder, EntryType, Header};

const RECORD_SIZE: usize = 20 * 512;
const SIZE_LIMIT: u64 = 1 << 33;

// The SML writer's PAX records and blocking factor determine the remote blob digest.
pub(super) struct ToolchainTar(Builder<File>);

impl ToolchainTar {
    pub(super) fn new(file: File) -> Self {
        Self(Builder::new(file))
    }

    pub(super) fn append(&mut self, source: &Path, name: &Path) -> io::Result<()> {
        let stat = fs::symlink_metadata(source)?;
        let mut path = name.as_os_str().as_encoded_bytes().to_vec();
        let kind = if stat.is_dir() {
            if !path.ends_with(b"/") {
                path.push(b'/');
            }
            EntryType::Directory
        } else if stat.is_symlink() {
            EntryType::Symlink
        } else if stat.is_file() {
            EntryType::Regular
        } else {
            return Err(io::Error::other(format!(
                "unsafe toolchain archive path: {}",
                name.display()
            )));
        };
        let link = if kind.is_symlink() {
            fs::read_link(source)?.into_os_string().into_encoded_bytes()
        } else {
            Vec::new()
        };
        let size = if kind.is_file() { stat.len() } else { 0 };
        self.extended(&path, &link, size)?;
        let header = header(&path, kind, stat.permissions().mode() & 0o7777, size, &link)?;
        if kind.is_file() {
            self.0.append(&header, File::open(source)?)
        } else {
            self.0.append(&header, io::empty())
        }
    }

    fn extended(&mut self, path: &[u8], link: &[u8], size: u64) -> io::Result<()> {
        let mut data = Vec::new();
        if link.len() > 100 {
            record(&mut data, "linkpath", link)?;
        }
        if path.len() > 100 || !path.is_ascii() {
            record(&mut data, "path", path)?;
        }
        if size >= SIZE_LIMIT {
            record(&mut data, "size", size.to_string().as_bytes())?;
        }
        if data.is_empty() {
            return Ok(());
        }
        let name = path.strip_suffix(b"/").unwrap_or(path);
        let mut pax = Vec::new();
        if let Some(slash) = name.iter().rposition(|byte| *byte == b'/') {
            let (parent, name) = name.split_at(slash);
            pax.extend_from_slice(parent);
            pax.extend_from_slice(b"/PaxHeaders/");
            pax.extend_from_slice(&name[1..]);
        } else {
            pax.extend_from_slice(b"./PaxHeaders/");
            pax.extend_from_slice(name);
        }
        let header = header(&pax, EntryType::XHeader, 0o644, data.len() as u64, b"")?;
        self.0.append(&header, data.as_slice())
    }

    pub(super) fn finish(mut self) -> io::Result<()> {
        self.0.finish()?;
        let file = self.0.get_mut();
        let size = file.stream_position()?;
        let padding = (RECORD_SIZE as u64 - size % RECORD_SIZE as u64) % RECORD_SIZE as u64;
        file.write_all(&[0; RECORD_SIZE][..usize::try_from(padding).expect("one tar record")])
    }
}

fn header(name: &[u8], kind: EntryType, mode: u32, size: u64, link: &[u8]) -> io::Result<Header> {
    let mut header = Header::new_ustar();
    header.set_mode(mode);
    header.set_uid(0);
    header.set_gid(0);
    header.set_size(if size >= SIZE_LIMIT { 0 } else { size });
    header.set_entry_type(kind);
    let name = &name[..name.len().min(100)];
    header.as_old_mut().name[..name.len()].copy_from_slice(name);
    header.set_link_name_literal(&link[..link.len().min(100)])?;
    header.set_cksum();
    let checksum = header.cksum()?;
    header
        .as_old_mut()
        .cksum
        .copy_from_slice(format!("{checksum:06o}\0 ").as_bytes());
    Ok(header)
}

fn record(data: &mut Vec<u8>, key: &str, value: &[u8]) -> io::Result<()> {
    let bytes = 3 + key.len() + value.len();
    let mut length = bytes + 1;
    while bytes + length.ilog10() as usize + 1 != length {
        length = bytes + length.ilog10() as usize + 1;
    }
    write!(data, "{length} {key}=")?;
    data.extend_from_slice(value);
    data.push(b'\n');
    Ok(())
}

use std::fmt::Write as _;
use std::io;

use crate::sha256_hex;

const HEADER: &str = "holbuild-remote-cache-action-v2";
const MARKER: &str = "manifest-text-v1\n";

/// The digest and uncompressed size in a remote action record.
#[derive(Clone, PartialEq, Eq)]
pub struct CacheBlob {
    digest: String,
    size: u64,
}

impl CacheBlob {
    /// # Errors
    /// The digest must be a lowercase SHA-256.
    pub fn new(digest: String, size: u64) -> io::Result<Self> {
        check_digest(&digest)?;
        Ok(Self { digest, size })
    }

    #[must_use]
    pub fn digest(&self) -> &str {
        &self.digest
    }

    #[must_use]
    pub fn size(&self) -> u64 {
        self.size
    }
}

/// A verified action envelope and its blob inventory.
pub struct RemoteAction {
    pub manifest: String,
    pub blobs: Vec<CacheBlob>,
}

impl RemoteAction {
    pub(crate) fn parse(text: &str) -> io::Result<Self> {
        let (header, manifest) = text
            .split_once(MARKER)
            .ok_or_else(|| invalid("remote action metadata missing manifest marker"))?;
        let mut lines = header.lines().filter(|line| !line.is_empty());
        match lines.next() {
            None => return Err(invalid("remote action metadata is empty")),
            Some(HEADER) => {}
            Some(_) => return Err(invalid("remote action metadata has unsupported header")),
        }
        let (mut checksum, mut size) = (None, None);
        let mut blobs = Vec::new();
        for line in lines {
            let fields: Vec<_> = line.split_ascii_whitespace().collect();
            match fields.as_slice() {
                ["manifest-sha256", digest] => {
                    checksum.get_or_insert(*digest);
                }
                ["manifest-size", bytes] => {
                    size.get_or_insert(*bytes);
                }
                ["blob", digest, bytes] => {
                    let bytes = bytes
                        .parse()
                        .map_err(|_| invalid("invalid remote blob size"))?;
                    blobs.push(CacheBlob::new((*digest).to_owned(), bytes)?);
                }
                _ => {}
            }
        }
        let checksum =
            checksum.ok_or_else(|| invalid("remote action metadata missing manifest SHA256"))?;
        if checksum != sha256_hex(manifest) {
            return Err(invalid("remote action metadata manifest SHA256 mismatch"));
        }
        let size = size.ok_or_else(|| invalid("remote action metadata missing manifest size"))?;
        if size != manifest.len().to_string() {
            return Err(invalid("remote action metadata manifest size mismatch"));
        }
        Ok(Self {
            manifest: manifest.to_owned(),
            blobs,
        })
    }

    pub(crate) fn render(&self) -> String {
        let hash = sha256_hex(&self.manifest);
        let size = self.manifest.len();
        let mut text = format!("{HEADER}\nmanifest-sha256 {hash}\nmanifest-size {size}\n");
        for blob in &self.blobs {
            writeln!(text, "blob {} {}", blob.digest, blob.size).ok();
        }
        text.push_str(MARKER);
        text.push_str(&self.manifest);
        text
    }
}

pub(crate) fn check_digest(digest: &str) -> io::Result<()> {
    if digest.len() == 64
        && digest
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        Ok(())
    } else {
        Err(invalid("invalid cache blob SHA256"))
    }
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

/// The Bazel action-cache digest used for a holbuild input key.
#[must_use]
pub fn remote_action_key(key: &str) -> String {
    sha256_hex(format!("holbuild-remote-ac-v1\n{key}\n"))
}

use std::fmt::Write as _;
use std::fs::File;
use std::io::{self, Read};
use std::path::Path;

use sha1::Sha1;
use sha2::{Digest, Sha256};

/// The data's SHA-1, for compatibility with the Git mirror cache.
#[must_use]
pub fn sha1_hex(data: impl AsRef<[u8]>) -> String {
    hex(&Sha1::digest(data))
}

/// The data's SHA-256, in lowercase hex.
#[must_use]
pub fn sha256_hex(data: impl AsRef<[u8]>) -> String {
    hex(&Sha256::digest(data))
}

/// SHA-256 of successive prefixes ending at the given ascending offsets.
#[must_use]
pub fn prefix_sha256s(data: &[u8], offsets: impl IntoIterator<Item = usize>) -> Vec<String> {
    let mut hasher = Sha256::new();
    let mut start = 0;
    offsets
        .into_iter()
        .map(|end| {
            hasher.update(&data[start..end]);
            start = end;
            hex(&hasher.clone().finalize())
        })
        .collect()
}

/// The file's SHA-256, in lowercase hex.
///
/// # Errors
///
/// When the file can't be opened or read.
pub fn file_sha256(path: &Path) -> io::Result<String> {
    file_digest(path, Sha256::new())
}

/// The file's SHA-1, in lowercase hex, for legacy HOL theory exports.
///
/// # Errors
///
/// When the file can't be opened or read.
pub fn file_sha1(path: &Path) -> io::Result<String> {
    file_digest(path, Sha1::new())
}

fn file_digest(path: &Path, mut hasher: impl Digest) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut buffer = vec![0; 1 << 16];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            return Ok(hex(&hasher.finalize()));
        }
        hasher.update(&buffer[..read]);
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes
        .iter()
        .fold(String::with_capacity(bytes.len() * 2), |mut text, byte| {
            write!(text, "{byte:02x}").ok();
            text
        })
}

from pathlib import Path

root = Path("crates/holbuild-driver/src")
p = root / "theory_keys.rs"
s = p.read_text()
s = 'use std::collections::BTreeMap;\n' + s
s = s.replace('use holbuild_core::{file_sha256, sha256_hex};', 'use holbuild_core::{file_sha256, sha256_hex};\nuse sha1::{Digest, Sha1};')
s = s.replace('let header = dat_header(&paths.dat)?;', 'let header = dat_header(&paths.dat)?;\n        let parent_hashes = parse_dat_parent_hashes(&header);')
s = s.replace('parent_hash(&header, name)?', 'parent_hashes.get(name)?')
s = s.replace('''        self.plan.dependency_order(node).into_iter().all(|index| {''', '''        let parent_hashes = parse_dat_parent_hashes(header);
        self.plan.dependency_order(node).into_iter().all(|index| {''', 1)
s = s.replace('let hash = parent_hash(header, name);', 'let hash = parent_hashes.get(name).copied();')
s = s.replace('dat_hash(&paths.sml)', 'dat_hash(&paths.dat)').replace('dat_hash(&TheoryPaths::new(parent).sml)', 'dat_hash(&TheoryPaths::new(parent).dat)').replace('dat_hash(&path.with_extension("sml"))', 'dat_hash(&path)')
a = s.index('fn dat_header(')
s = s[:a] + r'''fn dat_header(path: &Path) -> io::Result<String> {
    const CORE: &[u8] = b"(core-data";
    let mut reader = BufReader::with_capacity(65_536, fs::File::open(path)?);
    let mut header: Vec<u8> = Vec::new();
    loop {
        let chunk = reader.fill_buf()?;
        if chunk.is_empty() {
            break;
        }
        let scan_start = header.len().saturating_sub(CORE.len() - 1);
        let length = chunk.len();
        header.extend_from_slice(chunk);
        if let Some(position) = header[scan_start..]
            .windows(CORE.len())
            .position(|prefix| prefix == CORE)
        {
            header.truncate(scan_start + position);
            break;
        }
        reader.consume(length);
    }
    String::from_utf8(header).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

pub(crate) fn dat_hash(dat: &Path) -> io::Result<String> {
    if dat.extension().is_some_and(|ext| ext == "dat")
        && let Ok(source) = fs::read_to_string(dat.with_extension("sml"))
        && let Some(hash) = theory_digest(&source)
    {
        return Ok(hash.to_owned());
    }
    let mut reader = BufReader::new(fs::File::open(dat)?);
    let mut hash = Sha1::new();
    loop {
        let chunk = reader.fill_buf()?;
        if chunk.is_empty() {
            break;
        }
        hash.update(chunk);
        let size = chunk.len();
        reader.consume(size);
    }
    Ok(format!("{:x}", hash.finalize()))
}

pub(crate) fn theory_digest(source: &str) -> Option<&str> {
    let (_, tail) = source.split_once("hash =")?;
    let quoted = tail.trim_start();
    if quoted.as_bytes().get(41) != Some(&b'"') {
        return None;
    }
    quoted_hash(quoted)
}

fn quoted_hash(text: &str) -> Option<&str> {
    let value = text.strip_prefix('"')?.get(..40)?;
    value.bytes().all(|byte| byte.is_ascii_hexdigit()).then_some(value)
}

fn parse_dat_parent_hashes(header: &str) -> BTreeMap<&str, &str> {
    let mut parents = BTreeMap::new();
    for pair in header.split("(\"").skip(1) {
        if let Some((name, tail)) = pair.split_once('"')
            && let Some(hash) = tail.trim_start_matches([' ', '\n', '\t', '\r']).strip_prefix('.')
                .and_then(|after_dot| quoted_hash(after_dot.trim_start_matches([' ', '\n', '\t', '\r'])))
        {
            parents.entry(name).or_insert(hash);
        }
    }
    parents
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::{dat_hash, dat_header, parse_dat_parent_hashes};

    const HASH_A: &str = "0123456789abcdef0123456789abcdef01234567";
    const HASH_B: &str = "abcdef0123456789abcdef0123456789abcdef01";

    #[test]
    fn parent_tables_accept_whitespace_and_keep_the_first_valid_entry() {
        let header = format!(
            "noise before (\"A\" . \"{HASH_A}\") (\"B\"\n\t.\r \"{HASH_B}\") \
            (\"Bad\" . \"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz\") (\"Short\" . \"123\") \
            (\"Dup\" . \"1111111111111111111111111111111111111111\") \
            (\"Dup\" . \"2222222222222222222222222222222222222222\") noise after"
        );
        let parents = parse_dat_parent_hashes(&header);
        assert_eq!(parents.len(), 3);
        assert_eq!(parents["A"], HASH_A);
        assert_eq!(parents["B"], HASH_B);
        assert_eq!(parents["Dup"], "1111111111111111111111111111111111111111");
        assert!(!parents.contains_key("Bad"));
        assert!(!parents.contains_key("Short"));
    }

    #[test]
    fn reads_parent_pairs_across_buffer_boundaries() {
        let directory = tempfile::tempdir().unwrap();
        let file = directory.path().join("LargeTheory.dat");
        for length in [3_200_000, 3_500_000] {
            let pair = format!("(\"Parent\" . \"{HASH_A}\")");
            let mut data = vec![b'x'; 65_530];
            data.extend_from_slice(pair.as_bytes());
            data.resize(length, b'x');
            fs::write(&file, data).unwrap();
            let header = dat_header(&file).unwrap();
            assert_eq!(header.len(), length);
            assert_eq!(parse_dat_parent_hashes(&header)["Parent"], HASH_A);
        }
        let mut data = vec![b'x'; 65_530];
        data.extend_from_slice(b"(core-data ignored)");
        fs::write(&file, data).unwrap();
        assert_eq!(dat_header(&file).unwrap().len(), 65_530);
    }

    #[test]
    fn uses_raw_data_hash_when_older_exports_lack_a_literal() {
        let directory = tempfile::tempdir().unwrap();
        let file = directory.path().join("LegacyTheory.dat");
        fs::write(&file, b"abc").unwrap();
        assert_eq!(dat_hash(&file).unwrap(), "a9993e364706816aba3e25717850c26c9cd0d89d");
    }
}
'''
p.write_text(s)

p = root / "scheduler.rs"
s = p.read_text()
a = s.index('        if existing\n')
b = s.index('            return Ok(false);', a)
s = s[:a] + '''        if let Some(text) = existing.as_deref().filter(|text| kv::find(text, "input_key") == Some(key)) {
            if theory && (kv::find(text, "parent_hashes") != Some("v1") || kv::find(text, "theory_dat").is_none()) {
                let metadata = self.context.metadata(node, self.keys, timeout)?;
                outputs.record(&files, node, key, metadata)?;
            }
''' + s[b:]
p.write_text(s)

p = Path("crates/holbuild-driver/Cargo.toml")
s = p.read_text().replace('strsim =', 'sha1 = { version = "0.11.0", default-features = false }\nstrsim =')
p.write_text(s)

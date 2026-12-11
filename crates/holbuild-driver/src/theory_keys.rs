use std::collections::BTreeMap;
use std::fs;
use std::io::{self, BufRead, BufReader};
use std::path::Path;

use holbuild_core::{file_sha1, file_sha256, sha256_hex};

use crate::execution_options::timeout_text;
use crate::kv;
use crate::outputs::{TheoryPaths, hol_objs_copy, load_stem};
use crate::plan::{Node, Plan};
use crate::sources::Kind;

pub(crate) struct TheoryKeys<'a> {
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) toolchain: &'a str,
    pub(crate) heap_runtime: &'a str,
}

impl TheoryKeys<'_> {
    pub(crate) fn metadata(
        &self,
        node: &Node<'_>,
        keys: &[String],
        timeout: Option<f64>,
    ) -> io::Result<Vec<String>> {
        let input = self.output_context(node, keys);
        let mut lines = vec![
            format!("dependency_context_key={input}"),
            format!(
                "self_input_key={}",
                self.plan.self_key(node, self.toolchain)
            ),
        ];
        if let Ok(outputs) = self.dependency_outputs(node) {
            lines.push(format!("deps_output_key={outputs}"));
        }
        let paths = TheoryPaths::new(node);
        let header = dat_header(&paths.dat)?;
        let parent_hashes = parse_dat_parent_hashes(&header);
        lines.push(format!("theory_dat={}", dat_hash(&paths.dat)?));
        lines.push("parent_hashes=v1".to_owned());
        lines.extend(
            self.plan
                .dependency_order(node)
                .into_iter()
                .filter_map(|index| {
                    let source = self.plan.nodes[index].source;
                    let name = source.logical.strip_suffix("Theory")?;
                    if source.kind != Kind::TheoryScript {
                        return None;
                    }
                    let hash = parent_hashes.get(name)?;
                    Some(format!("parent_dat={name} {hash}"))
                }),
        );
        for (name, path) in node
            .extra_outputs
            .iter()
            .zip(crate::extra_outputs::paths(node))
        {
            let hash = file_sha256(&path)?;
            lines.push(format!("extra_output={hash} {name}"));
        }
        lines.push(format!("proof_timeout={}", timeout_text(timeout)));
        Ok(lines)
    }

    pub(crate) fn outputs_match(&self, node: &Node<'_>, metadata: &str) -> bool {
        let paths = TheoryPaths::new(node);
        Self::installed_output_matches(node, metadata)
            && dat_header(&paths.dat)
                .is_ok_and(|header| self.parents_match(node, metadata, &header))
    }

    pub(crate) fn installed_output_matches(node: &Node<'_>, metadata: &str) -> bool {
        if node.source.kind != Kind::TheoryScript {
            return true;
        }
        let paths = TheoryPaths::new(node);
        let installed = if let Some(hash) = kv::find(metadata, "theory_dat") {
            dat_hash(&paths.dat).is_ok_and(|current| current == hash)
        } else {
            let owner = node.source.path.to_string_lossy();
            [&paths.script_uo, &hol_objs_copy(&paths.script_uo)]
                .into_iter()
                .all(|path| {
                    fs::read_to_string(path)
                        .ok()
                        .and_then(|text| text.lines().last().map(str::to_owned))
                        .is_some_and(|line| line == owner)
                })
        };
        installed && Self::extra_outputs_match(node, metadata)
    }

    fn extra_outputs_match(node: &Node<'_>, metadata: &str) -> bool {
        node.extra_outputs
            .iter()
            .zip(crate::extra_outputs::paths(node))
            .all(|(name, path)| {
                let expected = kv::values(metadata, "extra_output").find_map(|value| {
                    let (hash, declaration) = value.split_once(' ')?;
                    (declaration == name).then_some(hash)
                });
                file_sha256(&path).is_ok_and(|hash| expected == Some(hash.as_str()))
            })
    }

    pub(crate) fn check_cache_parents(&self, node: &Node<'_>, dat: &Path) -> anyhow::Result<()> {
        if !self.parents_match(node, "", &dat_header(dat)?) {
            anyhow::bail!("cached theory parent hashes do not match installed dependencies");
        }
        Ok(())
    }

    fn parents_match(&self, node: &Node<'_>, metadata: &str, header: &str) -> bool {
        let has_table = kv::find(metadata, "parent_hashes") == Some("v1");
        let parent_hashes = parse_dat_parent_hashes(header);
        self.plan.dependency_order(node).into_iter().all(|index| {
            let parent = &self.plan.nodes[index];
            if parent.source.kind != Kind::TheoryScript {
                return true;
            }
            let name = parent.source.logical.trim_end_matches("Theory");
            let hash = parent_hashes.get(name).copied();
            let saved = kv::values(metadata, "parent_dat").find_map(|value| {
                let (parent, digest) = value.split_once(' ')?;
                (parent == name).then_some(digest)
            });
            (!has_table || saved == hash)
                && hash.is_none_or(|hash| {
                    dat_hash(&TheoryPaths::new(parent).dat).is_ok_and(|current| current == hash)
                })
        })
    }

    pub(crate) fn output_context(&self, node: &Node<'_>, keys: &[String]) -> String {
        match self.dependency_outputs(node) {
            Ok(outputs) => {
                let mut lines = vec![
                    "holbuild-dependency-context-v5".to_owned(),
                    format!("toolchain_key={}", self.toolchain),
                    format!("runtime={}", self.heap_runtime),
                    format!("deps_output_key={outputs}"),
                ];
                lines.extend(self.plan.preload_lines(node));
                sha256_hex(kv::render(&lines))
            }
            Err(_) => self
                .plan
                .dependency_key(node, keys, self.toolchain, self.heap_runtime),
        }
    }

    pub(crate) fn dependency_outputs(&self, node: &Node<'_>) -> io::Result<String> {
        let mut lines = vec!["holbuild-deps-output-v1".to_owned()];
        for index in self.plan.dependency_order(node) {
            let dep = &self.plan.nodes[index];
            lines.push(format!("{} {}", dep.source.key(), self.output_digest(dep)?));
        }
        Ok(sha256_hex(kv::render(&lines)))
    }

    fn output_digest(&self, node: &Node<'_>) -> io::Result<String> {
        let mut lines = vec!["holbuild-output-digest-v1".to_owned()];
        let files = if node.source.kind == Kind::TheoryScript {
            let paths = TheoryPaths::new(node);
            let mut files = vec![
                ("dat", paths.dat),
                ("sig", paths.sig),
                ("sml", paths.sml),
                ("ui", paths.theory_ui),
                ("uo", paths.theory_uo),
            ];
            if paths.trace.is_file() {
                files.push(("trace", paths.trace));
            }
            files
        } else {
            lines.push(format!("self {}", self.plan.self_key(node, self.toolchain)));
            let stem = load_stem(node.source);
            let extensions: &[_] = if node.source.kind == Kind::Sig {
                &["ui"]
            } else {
                &["ui", "uo"]
            };
            extensions
                .iter()
                .map(|extension| ("object", stem.with_added_extension(extension)))
                .collect()
        };
        for remapped in [false, true] {
            for (role, canonical) in &files {
                let path = if remapped {
                    hol_objs_copy(canonical)
                } else {
                    canonical.clone()
                };
                let hash = if *role == "dat" {
                    dat_hash(&path)?
                } else {
                    file_sha256(&path)?
                };
                let prefix = if remapped { "remapped " } else { "" };
                lines.push(format!("{prefix}{role} {hash}"));
            }
        }
        for (declaration, path) in node
            .extra_outputs
            .iter()
            .zip(crate::extra_outputs::paths(node))
        {
            lines.push(format!("extra {declaration} {}", file_sha256(&path)?));
        }
        Ok(sha256_hex(kv::render(&lines)))
    }
}

pub(crate) fn dat_parent_names(path: &Path) -> io::Result<Vec<String>> {
    let header = dat_header(path)?;
    Ok(parse_dat_parent_hashes(&header)
        .keys()
        .map(|&name| name.to_owned())
        .collect())
}

fn dat_header(path: &Path) -> io::Result<String> {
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
    file_sha1(dat)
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
    value
        .bytes()
        .all(|byte| byte.is_ascii_hexdigit())
        .then_some(value)
}

fn parse_dat_parent_hashes(header: &str) -> BTreeMap<&str, &str> {
    let mut parents = BTreeMap::new();
    for pair in header.split("(\"").skip(1) {
        if let Some((name, tail)) = pair.split_once('"')
            && let Some(hash) = tail
                .trim_start_matches([' ', '\n', '\t', '\r'])
                .strip_prefix('.')
                .and_then(|after_dot| {
                    quoted_hash(after_dot.trim_start_matches([' ', '\n', '\t', '\r']))
                })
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
        assert_eq!(
            dat_hash(&file).unwrap(),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
    }
}

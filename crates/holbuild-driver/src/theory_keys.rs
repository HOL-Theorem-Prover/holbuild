use std::fs;
use std::io::{self, BufRead, BufReader};
use std::path::Path;

use holbuild_core::{file_sha256, sha256_hex};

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
        lines.push(format!("theory_dat={}", dat_hash(&paths.sml)?));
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
                    let hash = parent_hash(&header, name)?;
                    Some(format!("parent_dat={name} {hash}"))
                }),
        );
        lines.push(format!("proof_timeout={}", timeout_text(timeout)));
        Ok(lines)
    }

    pub(crate) fn outputs_match(&self, node: &Node<'_>, metadata: &str) -> bool {
        let paths = TheoryPaths::new(node);
        let installed = if let Some(hash) = kv::find(metadata, "theory_dat") {
            dat_hash(&paths.sml).is_ok_and(|current| current == hash)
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
        installed
            && dat_header(&paths.dat)
                .is_ok_and(|header| self.parents_match(node, metadata, &header))
    }

    pub(crate) fn check_cache_parents(&self, node: &Node<'_>, dat: &Path) -> anyhow::Result<()> {
        if !self.parents_match(node, "", &dat_header(dat)?) {
            anyhow::bail!("cached theory parent hashes do not match installed dependencies");
        }
        Ok(())
    }

    fn parents_match(&self, node: &Node<'_>, metadata: &str, header: &str) -> bool {
        let has_table = kv::find(metadata, "parent_hashes") == Some("v1");
        self.plan.dependency_order(node).into_iter().all(|index| {
            let parent = &self.plan.nodes[index];
            if parent.source.kind != Kind::TheoryScript {
                return true;
            }
            let name = parent.source.logical.trim_end_matches("Theory");
            let hash = parent_hash(header, name);
            let saved = kv::values(metadata, "parent_dat").find_map(|value| {
                let (parent, digest) = value.split_once(' ')?;
                (parent == name).then_some(digest)
            });
            (!has_table || saved == hash)
                && hash.is_none_or(|hash| {
                    dat_hash(&TheoryPaths::new(parent).sml).is_ok_and(|current| current == hash)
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
            vec![
                ("dat", paths.dat),
                ("sig", paths.sig),
                ("sml", paths.sml),
                ("ui", paths.theory_ui),
                ("uo", paths.theory_uo),
            ]
        } else {
            lines.push(format!("self {}", self.plan.self_key(node, self.toolchain)));
            let stem = load_stem(node.source);
            vec![
                ("object", stem.with_added_extension("ui")),
                ("object", stem.with_added_extension("uo")),
            ]
        };
        for remapped in [false, true] {
            for (role, canonical) in &files {
                let path = if remapped {
                    hol_objs_copy(canonical)
                } else {
                    canonical.clone()
                };
                let hash = if *role == "dat" {
                    dat_hash(&path.with_extension("sml"))?
                } else {
                    file_sha256(&path)?
                };
                let prefix = if remapped { "remapped " } else { "" };
                lines.push(format!("{prefix}{role} {hash}"));
            }
        }
        Ok(sha256_hex(kv::render(&lines)))
    }
}

fn dat_header(path: &Path) -> io::Result<String> {
    let mut reader = BufReader::new(fs::File::open(path)?);
    let mut header = Vec::new();
    loop {
        let start = header.len();
        if reader.read_until(b'\n', &mut header)? == 0 {
            break;
        }
        if let Some(position) = header[start..]
            .windows(10)
            .position(|prefix| prefix == b"(core-data")
        {
            header.truncate(start + position);
            break;
        }
    }
    String::from_utf8(header).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

fn dat_hash(sml: &Path) -> io::Result<String> {
    let source = fs::read_to_string(sml)?;
    let hash = source
        .split_once("hash =")
        .and_then(|(_, tail)| quoted_hash(tail.trim_start()));
    hash.map(str::to_owned).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("no theory hash in {}", sml.display()),
        )
    })
}

fn quoted_hash(text: &str) -> Option<&str> {
    let value = text.strip_prefix('"')?.get(..40)?;
    (value.bytes().all(|byte| byte.is_ascii_hexdigit()) && text.as_bytes().get(41) == Some(&b'"'))
        .then_some(value)
}

fn parent_hash<'a>(dat: &'a str, name: &str) -> Option<&'a str> {
    let header = dat.split("(core-data").next()?;
    let marker = format!("(\"{name}\"");
    let (_, rest) = header.split_once(&marker)?;
    quoted_hash(rest.trim_start().strip_prefix('.')?.trim_start())
}

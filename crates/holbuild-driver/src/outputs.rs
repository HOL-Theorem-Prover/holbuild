use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::files::write_atomic;
use crate::kv;
use crate::plan::{Load, Node, Plan};
use crate::sources::Source;

/// Writes each node's load manifests and metadata under `.holbuild`.
pub(crate) struct Outputs<'a> {
    holbuild_dir: &'a Path,
    exact_toolchain_key: &'a str,
}

impl<'a> Outputs<'a> {
    pub(crate) fn new(holbuild_dir: &'a Path, exact_toolchain_key: &'a str) -> Self {
        Self {
            holbuild_dir,
            exact_toolchain_key,
        }
    }

    /// Brings every node up to date, in plan order; prints each one built.
    pub(crate) fn build(&self, plan: &Plan<'_>, keys: &[String]) -> Result<()> {
        for (node, key) in plan.nodes.iter().zip(keys) {
            let manifest = self.load_manifest(plan, node);
            let uo = self.object(node.source, "uo");
            let ui = self.object(node.source, "ui");
            let metadata_path = self.metadata_path(node.source);
            if up_to_date(&uo, &ui, &manifest, &metadata_path, key) {
                continue;
            }
            for (path, text) in [(&uo, manifest.as_str()), (&ui, "\n")] {
                write_atomic(path, text)?;
                write_atomic(&hol_objs_copy(path), text)?;
            }
            write_atomic(&metadata_path, &self.metadata(node.source, key))?;
            println!("{} built", node.source.logical);
        }
        Ok(())
    }

    fn object(&self, source: &Source, extension: &str) -> PathBuf {
        self.holbuild_dir
            .join("obj")
            .join(format!("{}.{extension}", source.relative_stem()))
    }

    fn metadata_path(&self, source: &Source) -> PathBuf {
        self.holbuild_dir
            .join("dep")
            .join(&source.package)
            .join(format!("{}.key", source.relative_path))
    }

    /// What the node loads, then its source, as Holmake's `.uo` files say.
    fn load_manifest(&self, plan: &Plan<'_>, node: &Node<'_>) -> String {
        let mut lines: Vec<String> = node
            .loads
            .iter()
            .map(|load| match load {
                Load::Theory(name) | Load::Library(name) => name.clone(),
                Load::Node(index) => self
                    .object(plan.nodes[*index].source, "uo")
                    .with_extension("")
                    .display()
                    .to_string(),
            })
            .collect();
        lines.push(node.source.path.display().to_string());
        kv::render(&lines)
    }

    fn metadata(&self, source: &Source, key: &str) -> String {
        kv::render(&[
            "holbuild-action-metadata-v1".to_owned(),
            format!("input_key={key}"),
            format!("toolchain_key={}", self.exact_toolchain_key),
            format!("kind={}", source.kind.name()),
            format!("package={}", source.package),
            format!("logical={}", source.logical),
            format!("source={}", source.relative_path),
            "cache=true".to_owned(),
            "always_reexecute=false".to_owned(),
        ])
    }
}

/// HOL's loader looks for objects in `.hol/objs` beside the source.
fn hol_objs_copy(path: &Path) -> PathBuf {
    let dir = path.parent().unwrap_or(Path::new("."));
    dir.join(".hol/objs")
        .join(path.file_name().unwrap_or_default())
}

fn up_to_date(uo: &Path, ui: &Path, manifest: &str, metadata: &Path, key: &str) -> bool {
    let manifests_current = [uo.to_path_buf(), hol_objs_copy(uo)]
        .iter()
        .all(|path| fs::read_to_string(path).is_ok_and(|text| text == manifest));
    let metadata_current = fs::read_to_string(metadata).is_ok_and(|text| {
        kv::find(&text, "input_key") == Some(key) && kv::find(&text, "proofs") != Some("cached")
    });
    manifests_current && ui.is_file() && metadata_current
}

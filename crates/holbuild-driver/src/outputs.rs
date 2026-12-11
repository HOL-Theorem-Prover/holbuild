use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::files::write_atomic;
use crate::kv;
use crate::plan::{Load, Node, Plan};
use crate::sources::Source;
use crate::toolchain::Toolchain;

/// Where each node's objects and key record go under `.holbuild`, and the
/// three stages of bringing a node up to date: check, execute, record.
pub(crate) struct Outputs<'a> {
    holbuild_dir: &'a Path,
    toolchain: &'a Toolchain,
}

/// What a node's build writes.
pub(crate) struct NodeOutputs {
    /// Each object's path and contents; HOL's loader reads a copy of each
    /// from `.hol/objs` beside it.
    objects: Vec<(PathBuf, String)>,
    record: PathBuf,
}

impl<'a> Outputs<'a> {
    pub(crate) fn new(holbuild_dir: &'a Path, toolchain: &'a Toolchain) -> Self {
        Self {
            holbuild_dir,
            toolchain,
        }
    }

    pub(crate) fn of(&self, plan: &Plan<'_>, node: &Node<'_>) -> NodeOutputs {
        let loads = node
            .loads
            .iter()
            .map(|load| match load {
                Load::Theory(name) | Load::Library(name) => name.clone(),
                Load::Node(index) => object_stem(plan.nodes[*index].source).display().to_string(),
            })
            .collect();
        let stem = object_stem(node.source);
        let objects = node
            .artifacts
            .objects(loads, &node.source.path)
            .into_iter()
            .flat_map(|object| {
                let mut path = stem.clone().into_os_string();
                path.push(format!(".{}", object.extension));
                let path = PathBuf::from(path);
                [
                    (hol_objs_copy(&path), object.text.clone()),
                    (path, object.text),
                ]
                .into_iter()
                .rev()
            })
            .collect();
        NodeOutputs {
            objects,
            record: self
                .holbuild_dir
                .join("dep")
                .join(&node.source.package.name)
                .join(format!("{}.key", node.source.relative_path)),
        }
    }

    pub(crate) fn record(&self, outputs: &NodeOutputs, node: &Node<'_>, key: &str) -> Result<()> {
        let source = node.source;
        let mut lines = vec![
            "holbuild-action-metadata-v1".to_owned(),
            format!("input_key={key}"),
            format!("toolchain_key={}", self.toolchain.exact_key()?),
            format!("kind={}", source.kind.name()),
            format!("package={}", source.package.name),
            format!("logical={}", source.logical),
            format!("source={}", source.relative_path),
        ];
        lines.extend(node.policy.lines());
        write_atomic(&outputs.record, &kv::render(&lines))?;
        Ok(())
    }
}

impl NodeOutputs {
    /// Whether the node's objects and record are those of KEY.
    pub(crate) fn current(&self, key: &str) -> bool {
        let objects_current = self
            .objects
            .iter()
            .all(|(path, text)| fs::read_to_string(path).is_ok_and(|found| found == *text));
        objects_current
            && fs::read_to_string(&self.record).is_ok_and(|text| {
                kv::find(&text, "input_key") == Some(key)
                    && kv::find(&text, "proofs") != Some("cached")
            })
    }

    pub(crate) fn write_objects(&self) -> Result<()> {
        for (path, text) in &self.objects {
            write_atomic(path, text)?;
        }
        Ok(())
    }
}

/// The source's object path without an extension.
fn object_stem(source: &Source) -> PathBuf {
    source.package.obj_dir.join(source.relative_stem())
}

fn hol_objs_copy(path: &Path) -> PathBuf {
    let dir = path.parent().unwrap_or(Path::new("."));
    dir.join(".hol/objs")
        .join(path.file_name().unwrap_or_default())
}

use std::path::{Path, PathBuf};
use std::{fs, io};

use anyhow::Result;
use holbuild_core::file_sha256;

use crate::execution_options::OutputHashes;
use crate::files::{remove_if_present, write_atomic};
use crate::kv;
use crate::plan::{Load, LoadOrder, Node, Plan, source_order};
use crate::sources::{Artifacts, Kind, Source};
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
    signature_objects: Option<[PathBuf; 2]>,
    theory: Option<TheoryPaths>,
    extra_outputs: Vec<PathBuf>,
}

impl<'a> Outputs<'a> {
    pub(crate) fn new(holbuild_dir: &'a Path, toolchain: &'a Toolchain) -> Self {
        Self {
            holbuild_dir,
            toolchain,
        }
    }

    pub(crate) fn of(&self, plan: &Plan<'_>, node: &Node<'_>) -> NodeOutputs {
        let loads = ordered_load_names(plan, node);
        let stem = load_stem(node.source);
        let objects = node
            .artifacts
            .objects(loads, &node.source.path)
            .into_iter()
            .flat_map(|object| {
                let path = with_object_extension(&stem, object.extension);
                [
                    (path.clone(), object.text.clone()),
                    (hol_objs_copy(&path), object.text),
                ]
            })
            .collect();
        let signature_objects = matches!(node.artifacts, Artifacts::Implementation).then(|| {
            let path = with_object_extension(&stem, "ui");
            let copy = hol_objs_copy(&path);
            [path, copy]
        });
        NodeOutputs {
            objects,
            signature_objects,
            theory: (node.source.kind == Kind::TheoryScript).then(|| TheoryPaths::new(node)),
            extra_outputs: crate::extra_outputs::paths(node).collect(),
            record: record_path(self.holbuild_dir, node.source),
        }
    }

    pub(crate) fn record(
        &self,
        outputs: &NodeOutputs,
        node: &Node<'_>,
        key: &str,
        metadata: Vec<String>,
        hashes: OutputHashes,
    ) -> Result<()> {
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
        lines.extend(metadata);
        lines.extend(node.policy.lines());
        lines.extend(node.extra_lines.iter().cloned());
        if hashes == OutputHashes::Emit {
            for path in outputs.hash_paths() {
                lines.push(format!(
                    "output-sha256={} {}",
                    path.display(),
                    file_sha256(&path)?
                ));
            }
        }
        write_atomic(&outputs.record, &kv::render(&lines))?;
        Ok(())
    }
}

impl NodeOutputs {
    pub(crate) fn invalidate(&self) -> io::Result<()> {
        remove_if_present(&self.record)
    }

    pub(crate) fn current_input_metadata(&self, key: &str) -> Option<String> {
        fs::read_to_string(&self.record)
            .ok()
            .filter(|text| kv::find(text, "input_key") == Some(key))
    }

    fn hash_paths(&self) -> Vec<PathBuf> {
        let mut paths = Vec::new();
        let mut append = |group: &[&PathBuf]| {
            paths.extend(group.iter().map(|&path| path.clone()));
            paths.extend(group.iter().map(|path| hol_objs_copy(path)));
        };
        if let Some(theory) = &self.theory {
            append(&[&theory.sig, &theory.sml]);
            append(&[&theory.script_uo, &theory.theory_ui, &theory.theory_uo]);
            append(&[&theory.dat]);
            if theory.trace.is_file() {
                append(&[&theory.trace]);
            }
        } else {
            let mut objects: Vec<_> = self
                .objects
                .as_chunks::<2>()
                .0
                .iter()
                .map(|[(path, _), _]| path)
                .collect();
            if let Some([signature, _]) = &self.signature_objects {
                objects.push(signature);
            }
            objects.sort_unstable();
            append(&objects);
        }
        paths.extend(self.extra_outputs.iter().cloned());
        paths
    }

    pub(crate) fn metadata(&self, require_trace: bool) -> Option<String> {
        let objects_current = self
            .objects
            .iter()
            .all(|(path, text)| fs::read_to_string(path).is_ok_and(|found| found == *text));
        let present = objects_current
            && self
                .signature_objects
                .as_ref()
                .is_none_or(|paths| paths.iter().all(|path| path.is_file()))
            && self
                .theory
                .as_ref()
                .is_none_or(|paths| paths.present(require_trace))
            && self.extra_outputs.iter().all(|path| path.is_file());
        if present {
            fs::read_to_string(&self.record)
                .ok()
                .filter(|text| kv::find(text, "proofs") != Some("cached"))
        } else {
            None
        }
    }

    pub(crate) fn write_objects(&self) -> Result<()> {
        for (path, text) in &self.objects {
            write_atomic(path, text)?;
        }
        Ok(())
    }
}

/// The names HOL loads before the node; a signature loads with its
/// implementation.
pub(crate) fn ordered_load_names(plan: &Plan<'_>, node: &Node<'_>) -> Vec<String> {
    named_loads(plan, node.loads.iter())
}

pub(crate) fn preload_names(plan: &Plan<'_>, node: &Node<'_>) -> Vec<String> {
    named_loads(plan, node.preloads())
}

fn named_loads<'a>(plan: &Plan<'_>, loads: impl Iterator<Item = &'a Load>) -> Vec<String> {
    loads
        .filter_map(|load| match load {
            Load::Theory(name) | Load::Library(name) => Some(name.clone()),
            Load::Node(index) => {
                let source = plan.nodes[*index].source;
                (source.kind != Kind::Sig).then(|| load_stem(source).display().to_string())
            }
        })
        .collect()
}

fn with_object_extension(stem: &Path, extension: &str) -> PathBuf {
    let mut path = stem.as_os_str().to_os_string();
    path.push(format!(".{extension}"));
    path.into()
}

/// Where HOL loads this source, without an extension.
pub(crate) fn load_stem(source: &Source) -> PathBuf {
    match source.kind {
        Kind::TheoryScript => source
            .package
            .obj_dir
            .join(source.relative_dir())
            .join(&source.logical),
        _ => source.package.obj_dir.join(source.relative_stem()),
    }
}

pub(crate) fn hol_objs_copy(path: &Path) -> PathBuf {
    let dir = path.parent().unwrap_or(Path::new("."));
    dir.join(".hol/objs")
        .join(path.file_name().unwrap_or_default())
}

pub(crate) fn record_path(holbuild: &Path, source: &Source) -> PathBuf {
    holbuild
        .join("dep")
        .join(&source.package.name)
        .join(format!("{}.key", source.relative_path))
}

pub(crate) struct TheoryPaths {
    pub(crate) dat: PathBuf,
    pub(crate) sig: PathBuf,
    pub(crate) sml: PathBuf,
    pub(crate) trace: PathBuf,
    pub(crate) theory_ui: PathBuf,
    pub(crate) theory_uo: PathBuf,
    pub(crate) script_uo: PathBuf,
}

impl TheoryPaths {
    pub(crate) fn new(node: &Node<'_>) -> Self {
        Self::for_source(node.source)
    }

    pub(crate) fn for_source(source: &Source) -> Self {
        let script = source.package.obj_dir.join(source.relative_stem());
        let stem = load_stem(source);
        let suffix = |ext: &str| stem.with_added_extension(ext);
        Self {
            dat: suffix("dat"),
            sig: suffix("sig"),
            sml: suffix("sml"),
            trace: suffix("tr.gz"),
            theory_ui: suffix("ui"),
            theory_uo: suffix("uo"),
            script_uo: script.with_added_extension("uo"),
        }
    }

    pub(crate) fn present(&self, require_trace: bool) -> bool {
        [
            &self.dat,
            &self.sig,
            &self.sml,
            &self.theory_ui,
            &self.theory_uo,
            &self.script_uo,
        ]
        .into_iter()
        .chain(require_trace.then_some(&self.trace))
        .all(|path| {
            [path, &hol_objs_copy(path)].into_iter().all(|path| {
                fs::metadata(path).is_ok_and(|metadata| metadata.is_file() && metadata.len() > 0)
            })
        })
    }
}

pub(crate) fn relocate_dat(mut sml: String, stage: &Path, installed: &Path) -> String {
    let installed = installed.to_string_lossy();
    sml = sml.replace(stage.to_string_lossy().as_ref(), &installed);
    for ancestor in stage.ancestors().skip(1) {
        if let Ok(marker) = fs::read_to_string(ancestor.join(".holpath")) {
            let name = marker.trim_end_matches('\n');
            if !name.is_empty()
                && !name.chars().any(char::is_whitespace)
                && let Ok(relative) = stage.strip_prefix(ancestor)
            {
                let name = format!("$({name})/{}", relative.display());
                sml = sml.replace(&name, &installed);
            }
        }
    }
    sml
}

pub(crate) fn ordered_generated_loads(
    plan: &Plan<'_>,
    names: impl IntoIterator<Item = String>,
) -> Result<Vec<String>> {
    resolve_generated_loads(names, |name| {
        Ok(plan
            .nodes
            .iter()
            .find(|node| node.source.logical == name)
            .map(|node| {
                let source = node.source;
                (
                    source_order(source),
                    load_stem(source).display().to_string(),
                )
            }))
    })
}

pub(crate) fn resolve_generated_loads(
    names: impl IntoIterator<Item = String>,
    resolve: impl Fn(&str) -> Result<Option<(LoadOrder, String)>>,
) -> Result<Vec<String>> {
    let mut loads = names
        .into_iter()
        .map(|name| {
            Ok(resolve(&name)?
                .unwrap_or_else(|| ((0, String::new(), "sigobj".to_owned(), name.clone()), name)))
        })
        .collect::<Result<Vec<_>>>()?;
    loads.sort();
    loads.dedup();
    Ok(loads.into_iter().map(|(_, stem)| stem).collect())
}

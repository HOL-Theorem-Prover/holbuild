use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{Result, bail};
use holbuild_core::{file_sha256, sha256_hex};
use serde::Serialize;

use crate::archive::{CACHE_FORMAT, CACHE_PART, CAPSULE_FORMAT, PACKAGE_PART, TarContents};
use crate::files::write_atomic;
use crate::fs_cache::CacheEntry;
use crate::project::{GitDependency, PackageSnapshot, Project, display_git};
use crate::sources::{Kind, Source};
use crate::theory_cache::TheoryCache;

pub(crate) struct Export<'a> {
    pub(crate) path: &'a Path,
    pub(crate) sidecar: Option<&'a Path>,
    pub(crate) project: &'a Project,
    pub(crate) hol: &'a GitDependency,
    pub(crate) toolchain_key: &'a str,
    pub(crate) targets: &'a [String],
    pub(crate) closure: bool,
    pub(crate) sources_only: bool,
}

pub(crate) struct ExportAction<'a> {
    pub(crate) source: &'a Source,
    pub(crate) key: &'a str,
}

impl Export<'_> {
    pub(crate) fn write(
        &self,
        cache: &TheoryCache<'_>,
        actions: &[ExportAction<'_>],
    ) -> Result<()> {
        let mut contents = TarContents::default();
        let metadata = Origin::new(self.project, self.hol)?;
        let mut descriptions = Vec::new();
        if !self.sources_only {
            if actions.is_empty() {
                bail!("export found no theory build outputs in the selected targets");
            }
            self.add_cache(&mut contents, cache, actions, &metadata)?;
            descriptions.push(format!("{} cache action(s)", actions.len()));
        }
        if !self.closure {
            self.add_package(&mut contents)?;
            descriptions.push(format!("the source snapshot of {}", self.project.name));
        }
        contents.write(self.path)?;
        if let Some(sidecar) = self.sidecar {
            self.write_sidecar(sidecar, metadata, actions.len())?;
        }
        println!(
            "exported {} to {}",
            descriptions.join(" and "),
            self.path.display()
        );
        Ok(())
    }

    fn add_package(&self, contents: &mut TarContents) -> Result<()> {
        let root = Path::new(PACKAGE_PART);
        let source_root = root.join("source");
        contents.directory(&source_root);
        let PackageSnapshot { files, directories } = self.project.snapshot()?;
        for directory in directories {
            contents.directory(&source_root.join(directory));
        }
        for relative in files {
            let path = self.project.root.join(&relative);
            let mode = if fs::metadata(&path)?.permissions().mode() & 0o111 != 0 {
                0o755
            } else {
                0o644
            };
            contents.file(source_root.join(relative), path, mode);
        }
        let version = env!("CARGO_PKG_VERSION");
        let mut lines = vec![
            CAPSULE_FORMAT.to_owned(),
            format!("name={}", self.project.name),
        ];
        if let Some(version) = self.project.capsule_version() {
            lines.push(format!("version={version}"));
        }
        lines.extend([
            format!("toolchain_key={}", self.toolchain_key),
            format!("holbuild_version={version}"),
        ]);
        contents.text(root.join("manifest"), crate::kv::render(&lines));
        Ok(())
    }

    fn add_cache(
        &self,
        contents: &mut TarContents,
        cache: &TheoryCache<'_>,
        actions: &[ExportAction<'_>],
        origin: &Origin,
    ) -> Result<()> {
        let root = Path::new(CACHE_PART);
        let version = env!("CARGO_PKG_VERSION");
        let mut lines = vec![
            CACHE_FORMAT.to_owned(),
            format!("created_by=holbuild {version}"),
            format!("holbuild_version={version}"),
        ];
        lines.extend(origin.lines());
        lines.push(format!("target_count={}", self.targets.len()));
        lines.push(format!("action_count={}", actions.len()));
        lines.extend(self.targets.iter().map(|target| format!("target {target}")));
        let mut blobs = BTreeSet::new();
        for action in actions {
            let entry = read_entry(cache, action)?;
            let relative = Path::new("actions").join(action.key).join("manifest");
            contents.text(root.join(&relative), entry.text.clone());
            contents.text(self.package_view(action.source).join(relative), entry.text);
            for digest in entry.blobs {
                if blobs.insert(digest.clone()) {
                    let source = cache.blob(&digest);
                    if file_sha256(&source)? != digest {
                        bail!("source cache blob corrupt: {digest} (local blob SHA256 mismatch)");
                    }
                    contents.file(root.join("blobs").join(&digest), source, 0o644);
                }
            }
            lines.push(format!("action {}", action.key));
        }
        self.package_indexes(contents, actions);
        contents.text(root.join("manifest"), crate::kv::render(&lines));
        Ok(())
    }

    fn package_view(&self, source: &Source) -> PathBuf {
        let root = Path::new(CACHE_PART);
        if source.package.name == self.project.name {
            return root.join("project");
        }
        let name = &source.package.name;
        let readable: String = name
            .chars()
            .map(|character| {
                if character.is_ascii_alphanumeric() || matches!(character, '_' | '-') {
                    character
                } else {
                    '_'
                }
            })
            .collect();
        root.join("deps")
            .join(format!("{readable}-{}", &sha256_hex(name)[..12]))
    }

    fn package_indexes(&self, contents: &mut TarContents, actions: &[ExportAction<'_>]) {
        let mut groups = std::collections::BTreeMap::<PathBuf, Vec<&ExportAction<'_>>>::new();
        for action in actions {
            groups
                .entry(self.package_view(action.source))
                .or_default()
                .push(action);
        }
        for (dir, group) in groups {
            let name = &group[0].source.package.name;
            let role = if name == &self.project.name {
                "project"
            } else {
                "dependency"
            };
            let mut text = vec![
                "holbuild-hbx-package-v1".to_owned(),
                format!("role={role}"),
                format!("package={name}"),
                format!("action_count={}", group.len()),
            ];
            text.extend(group.iter().flat_map(|action| {
                [
                    format!("action {}", action.key),
                    format!("logical {} {}", action.key, action.source.logical),
                    format!("source {} {}", action.key, action.source.relative_path),
                ]
            }));
            contents.text(dir.join("manifest"), crate::kv::render(&text));
        }
    }

    fn write_sidecar(&self, path: &Path, origin: Origin, action_count: usize) -> Result<()> {
        let metadata = Metadata {
            format: "holbuild-hbx-metadata-v1",
            archive_format: (!self.sources_only).then_some(CACHE_FORMAT),
            capsule_format: (!self.closure).then_some(CAPSULE_FORMAT),
            archive: self
                .path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            sha256: file_sha256(self.path)?,
            size: fs::metadata(self.path)?.len(),
            name: &self.project.name,
            toolchain_key: self.toolchain_key,
            version: self.project.capsule_version(),
            dependencies: self
                .project
                .git_dependencies()
                .filter(|(name, _)| *name != "hol")
                .chain([("hol", self.hol)])
                .map(|(name, dependency)| DependencyMetadata {
                    name,
                    git: display_git(&dependency.git),
                    rev: &dependency.rev,
                })
                .collect(),
            targets: self.targets,
            action_count,
            holbuild_version: env!("CARGO_PKG_VERSION"),
            origin,
        };
        write_atomic(
            path,
            &format!("{}\n", serde_json::to_string_pretty(&metadata)?),
        )?;
        Ok(())
    }
}

fn read_entry(cache: &TheoryCache<'_>, action: &ExportAction<'_>) -> Result<CacheEntry> {
    let entry = cache.checked(action.key, false, |_| Ok(()))?;
    let logical = &action.source.logical;
    entry.ok_or_else(|| anyhow::anyhow!(
        "target {logical} is not built in the cache; run `holbuild build {logical}` first, or use `holbuild export --build`"
    ))
}

pub(crate) fn selected_actions<'a>(
    nodes: impl Iterator<Item = (&'a Source, &'a str)>,
) -> Vec<ExportAction<'a>> {
    nodes
        .filter(|(source, _)| source.kind == Kind::TheoryScript)
        .map(|(source, key)| ExportAction { source, key })
        .collect()
}

#[derive(Serialize)]
struct Metadata<'a> {
    format: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    archive_format: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    capsule_format: Option<&'static str>,
    archive: String,
    sha256: String,
    size: u64,
    name: &'a str,
    toolchain_key: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    version: Option<&'a str>,
    dependencies: Vec<DependencyMetadata<'a>>,
    targets: &'a [String],
    action_count: usize,
    holbuild_version: &'static str,
    #[serde(flatten)]
    origin: Origin,
}

#[derive(Serialize)]
struct DependencyMetadata<'a> {
    name: &'a str,
    git: String,
    rev: &'a str,
}

#[derive(Serialize)]
struct Origin {
    created_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    source_repo: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    source_rev: Option<String>,
    hol_repo: String,
    hol_rev: String,
}

impl Origin {
    fn new(project: &Project, hol: &GitDependency) -> Result<Self> {
        Ok(Self {
            created_at: time::OffsetDateTime::now_utc()
                .replace_nanosecond(0)?
                .format(&time::format_description::well_known::Rfc3339)?,
            source_repo: git_value(&project.root, &["config", "--get", "remote.origin.url"])
                .map(|url| display_git(&url)),
            source_rev: git_value(&project.root, &["rev-parse", "HEAD"]),
            hol_repo: display_git(&hol.git),
            hol_rev: hol.rev.clone(),
        })
    }

    fn lines(&self) -> impl Iterator<Item = String> + '_ {
        [
            ("created_at", Some(self.created_at.as_str())),
            ("source_repo", self.source_repo.as_deref()),
            ("source_rev", self.source_rev.as_deref()),
            ("hol_repo", Some(self.hol_repo.as_str())),
            ("hol_rev", Some(self.hol_rev.as_str())),
        ]
        .into_iter()
        .filter_map(|(name, value)| {
            value.map(|value| format!("{name}={}", value.replace(['\n', '\r'], " ")))
        })
    }
}

fn git_value(root: &Path, args: &[&str]) -> Option<String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .output()
        .ok()?;
    output.status.success().then(|| {
        String::from_utf8_lossy(&output.stdout)
            .trim_end()
            .to_owned()
    })
}

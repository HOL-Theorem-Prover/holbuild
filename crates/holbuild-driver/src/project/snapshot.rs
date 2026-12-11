mod sml;

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Result, anyhow, bail};

use super::dependency::Dependency;
use super::{LocalConfig, Project, under, wildcard_match};
use crate::sources::{self, Package};

pub(super) struct PackageSnapshot {
    pub(super) files: Vec<String>,
    pub(super) directories: Vec<String>,
}

impl PackageSnapshot {
    pub(super) fn read(manifest: &Path) -> Result<Self> {
        let root = manifest.parent().unwrap_or_else(|| Path::new("."));
        let artifacts = root.join(".holbuild");
        let project = Project::load(
            manifest,
            root.to_owned(),
            root.to_owned(),
            LocalConfig::default(),
        )?;
        let snapshot = Inventory {
            root,
            outputs: project.generators.outputs().collect(),
        };
        let package = Arc::new(Package {
            name: project.name.clone(),
            root: root.to_owned(),
            obj_dir: artifacts.join("obj"),
            actions: Arc::clone(&project.actions),
            generators: Arc::clone(&project.generators),
            tier: 1,
            is_project_root: true,
            toolchain_dir: None,
        });
        snapshot.validate_outputs()?;
        let sources = sources::discover(&project.sources, &package)?;
        let mut files = BTreeSet::new();
        snapshot.file(manifest, "manifest", &mut files)?;
        for action in project.actions.values() {
            for path in &action.inputs {
                snapshot.declared(root, path, &mut files)?;
            }
        }
        for source in sources {
            if snapshot.outputs.contains(source.relative_path.as_str()) {
                continue;
            }
            snapshot.file(&source.path, "source", &mut files)?;
            let source_dir = root.join(source.relative_dir());
            for path in sml::inline_inputs(&fs::read(&source.path)?)? {
                snapshot.declared(&source_dir, &path, &mut files)?;
            }
        }
        for generator in &project.generators.entries {
            for input in &generator.inputs {
                snapshot.file(&under(root, input), "generator input", &mut files)?;
            }
        }
        for dependency in project.dependencies.values() {
            if let Dependency::Shim { manifest, .. } = dependency {
                snapshot.file(&under(root, manifest), "shim manifest", &mut files)?;
            }
        }
        let directories = snapshot.directories(&project.sources.members)?;
        Ok(Self {
            files: files.into_iter().collect(),
            directories,
        })
    }
}

struct Inventory<'a> {
    root: &'a Path,
    outputs: BTreeSet<&'a str>,
}

impl Inventory<'_> {
    fn validate_outputs(&self) -> Result<()> {
        for output in &self.outputs {
            if Path::new(output).file_name().is_some_and(|name| {
                super::MANIFEST_NAMES
                    .iter()
                    .any(|manifest| name == *manifest)
            }) {
                bail!("generator output is named like a manifest: {output}");
            }
        }
        Ok(())
    }

    fn relative<'a>(&self, path: &'a Path) -> Result<&'a str> {
        path.strip_prefix(self.root)
            .map_err(|_| {
                anyhow!(
                    "snapshot path is outside the package root: {}",
                    path.display()
                )
            })?
            .to_str()
            .ok_or_else(|| anyhow!("snapshot path is not UTF-8: {}", path.display()))
    }

    fn omitted(&self, path: &str) -> bool {
        self.outputs.contains(path)
            || path
                .split('/')
                .any(|part| matches!(part, ".git" | ".holbuild"))
            || path.rsplit('/').next() == Some(".holconfig.toml")
    }

    fn reject_links(&self, relative: &str) -> Result<()> {
        let mut prefix = PathBuf::new();
        for part in Path::new(relative).components() {
            prefix.push(part);
            if self.root.join(&prefix).is_symlink() {
                bail!("symlink in package snapshot: {}", prefix.display());
            }
        }
        Ok(())
    }

    fn generated_under(&self, relative: &str) -> bool {
        self.outputs
            .iter()
            .any(|output| Path::new(output).starts_with(relative))
    }

    fn file(&self, path: &Path, label: &str, files: &mut BTreeSet<String>) -> Result<()> {
        let relative = self.relative(path)?;
        if self.omitted(relative) {
            return Ok(());
        }
        self.reject_links(relative)?;
        if path.is_file() {
            files.insert(relative.to_owned());
        } else if !self.generated_under(relative) {
            bail!("{label} not found: {relative}");
        }
        Ok(())
    }

    fn declared(&self, base: &Path, pattern: &str, files: &mut BTreeSet<String>) -> Result<()> {
        if pattern.contains(['*', '?']) {
            return self.walk(
                base,
                &|path| {
                    path.strip_prefix(base).is_ok_and(|relative| {
                        wildcard_match(pattern.as_bytes(), relative.as_os_str().as_encoded_bytes())
                    })
                },
                files,
            );
        }
        let path = under(base, pattern);
        let relative = self.relative(&path)?;
        if self.omitted(relative) {
            return Ok(());
        }
        self.reject_links(relative)?;
        if path.is_dir() {
            return self.walk(&path, &|_| true, files);
        }
        self.file(&path, "extra dependency", files)
    }

    fn walk(
        &self,
        directory: &Path,
        matches: &impl Fn(&Path) -> bool,
        files: &mut BTreeSet<String>,
    ) -> Result<()> {
        for entry in fs::read_dir(directory)? {
            let entry = entry?;
            let path = entry.path();
            let relative = self.relative(&path)?;
            if self.omitted(relative) {
                continue;
            }
            let kind = entry.file_type()?;
            if kind.is_dir() {
                self.walk(&path, matches, files)?;
            } else if matches(&path) {
                self.reject_links(relative)?;
                if kind.is_file() {
                    files.insert(relative.to_owned());
                }
            }
        }
        Ok(())
    }

    fn directories(&self, members: &[String]) -> Result<Vec<String>> {
        let mut directories = BTreeSet::new();
        for member in members {
            let path = under(self.root, member);
            let relative = self.relative(&path)?;
            if !relative.is_empty() && path.is_dir() && !self.omitted(relative) {
                self.reject_links(relative)?;
                directories.insert(relative.to_owned());
            }
        }
        Ok(directories.into_iter().collect())
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::path::Path;

    use anyhow::Result;

    use super::PackageSnapshot;

    fn file(root: &Path, path: &str, content: &str) -> Result<()> {
        let path = root.join(path);
        fs::create_dir_all(path.parent().unwrap())?;
        fs::write(path, content)?;
        Ok(())
    }

    fn fixture(root: &Path) -> Result<()> {
        file(
            root,
            "holproject.toml",
            r#"
[project]
name = "snap"

[dependencies.dep]
git = "https://example.invalid/dep"
rev = "0123456789abcdef0123456789abcdef01234567"

[dependencies.keccak]
from = "dep"
path = "sub"
manifest = "shims/keccak.toml"

[build]
members = ["src", "empty"]
exclude_globs = ["*/Selftest.sml"]

[actions.ATheory]
extra_inputs = ["data/manifest-input.txt", "gendata", "gendata/out.txt"]

[[generate]]
name = "gen"
command = ["true"]
inputs = ["gen/input.txt"]
outputs = ["src/Generated.sml", "data/dir/gen.out", "gendata/out.txt"]

[[generate]]
name = "chained"
command = ["true"]
inputs = ["./data/dir/gen.out"]
outputs = ["gendata/chained.txt"]
"#,
        )?;
        file(
            root,
            "src/AScript.sml",
            r#"
(* nested (* holbuild_extra_deps ["missing.txt"] *) comment *)
val () = holbuild_extra_deps ["../data/dir"];
val () = holbuild_extra_deps ["globdata/*.txt"];
"#,
        )?;
        for path in [
            "src/B.sml",
            "src/Selftest.sml",
            "data/manifest-input.txt",
            "data/dir/a.txt",
            "data/dir/sub/b.txt",
            "data/dir/.holbuild/state",
            "gen/input.txt",
            "src/globdata/g1.txt",
            "src/globdata/g2.txt",
            "src/globdata/skipped.dat",
            "shims/keccak.toml",
            "README.md",
            "data/undeclared.txt",
            "notes/other.txt",
            ".git/config",
        ] {
            file(root, path, "x\n")?;
        }
        fs::create_dir(root.join("empty"))?;
        Ok(())
    }

    const FILES: &[&str] = &[
        "data/dir/a.txt",
        "data/dir/sub/b.txt",
        "data/manifest-input.txt",
        "gen/input.txt",
        "holproject.toml",
        "shims/keccak.toml",
        "src/AScript.sml",
        "src/B.sml",
        "src/globdata/g1.txt",
        "src/globdata/g2.txt",
    ];

    #[test]
    fn snapshot_uses_committed_inputs_in_both_clean_and_generated_trees() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        fixture(root)?;
        let manifest = root.join("holproject.toml");
        let clean = PackageSnapshot::read(&manifest)?;
        assert_eq!(clean.files, FILES);
        assert_eq!(clean.directories, ["empty", "src"]);
        file(
            root,
            ".holconfig.toml",
            "[build]\nexclude = [\"src/B.sml\"]\n",
        )?;
        file(
            root,
            "src/Generated.sml",
            "val () = holbuild_extra_deps [\"../notes/other.txt\"];\n",
        )?;
        file(root, "data/dir/gen.out", "generated")?;
        file(root, "gendata/chained.txt", "generated")?;
        symlink("../README.md", root.join("gendata/out.txt"))?;
        symlink("../data", root.join("src/linkdir"))?;
        symlink("nowhere", root.join("src/dangling"))?;
        let built = PackageSnapshot::read(&manifest)?;
        assert_eq!(built.files, FILES);
        assert_eq!(built.directories, clean.directories);
        Ok(())
    }

    #[test]
    fn snapshot_rejects_referenced_links_missing_inputs_and_generated_manifests() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        fixture(root)?;
        let manifest = root.join("holproject.toml");
        let assert_error = |expected: &str| {
            let error = PackageSnapshot::read(&manifest).err().unwrap();
            assert!(error.to_string().contains(expected), "{error:#}");
        };
        for (link, target) in [
            ("data/dir/link.txt", "../manifest-input.txt"),
            ("src/globdata/g3.txt", "nowhere"),
        ] {
            symlink(target, root.join(link))?;
            assert_error(&format!("symlink in package snapshot: {link}"));
            fs::remove_file(root.join(link))?;
        }
        for (link, target) in [
            ("data/manifest-input.txt", "../README.md"),
            ("gen/input.txt", "nowhere"),
        ] {
            fs::remove_file(root.join(link))?;
            symlink(target, root.join(link))?;
            assert_error(&format!("symlink in package snapshot: {link}"));
            fs::remove_file(root.join(link))?;
            file(root, link, "x")?;
        }
        file(
            root,
            "src/B.sml",
            "val () = holbuild_extra_deps [\"../../escape.txt\"];\n",
        )?;
        assert_error("snapshot path is outside the package root:");
        file(root, "src/B.sml", "structure B = struct end\n")?;
        fs::remove_file(root.join("data/manifest-input.txt"))?;
        assert_error("extra dependency not found: data/manifest-input.txt");
        let text = fs::read_to_string(&manifest)?.replace(
            "\"gendata/chained.txt\"",
            "\"gendata/chained.txt\", \"src/sub/holproject.toml\"",
        );
        fs::write(&manifest, text)?;
        assert_error("generator output is named like a manifest: src/sub/holproject.toml");
        Ok(())
    }
}

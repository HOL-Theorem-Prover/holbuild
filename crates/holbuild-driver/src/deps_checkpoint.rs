use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::files::{remove_if_present, write_atomic};
use crate::kv;
use crate::local_heap::{StateFamily, place_heap, same_path};
use crate::saved_state::resume_parent;
use crate::sources::Source;

pub(crate) struct DepsCheckpoint {
    pub(crate) path: PathBuf,
    ok_text: String,
    family: PathBuf,
    context: String,
}

impl DepsCheckpoint {
    pub(crate) fn new(holbuild: &Path, source: &Source, context: &str) -> Self {
        let family = checkpoint_family(holbuild, source);
        let path = family
            .with_added_extension("deps")
            .join(context)
            .join("deps_loaded.save");
        let ok_text = kv::render(&[
            "holbuild-checkpoint-ok-v2".to_owned(),
            "kind=deps_loaded".to_owned(),
            format!("deps_key={context}"),
        ]);
        Self {
            path,
            ok_text,
            family,
            context: context.to_owned(),
        }
    }

    pub(crate) fn marked(&self) -> bool {
        self.path.is_file()
            && fs::read_to_string(self.path.with_added_extension("ok"))
                .is_ok_and(|text| text == self.ok_text)
    }

    pub(crate) fn has_other_context(&self) -> bool {
        fs::read_dir(self.family.with_added_extension("deps")).is_ok_and(|entries| {
            entries.flatten().any(|entry| {
                let key = entry.file_name();
                let key = key.to_string_lossy();
                if key == self.context {
                    return false;
                }
                let state = entry.path().join("deps_loaded.save");
                state.is_file()
                    && fs::read_to_string(state.with_added_extension("ok")).is_ok_and(|text| {
                        kv::find(&text, "kind") == Some("deps_loaded")
                            && kv::find(&text, "deps_key") == Some(&key)
                    })
            })
        })
    }

    pub(crate) fn usable(&self, base: &Path) -> bool {
        self.marked() && self.matches_base(base)
    }

    pub(crate) fn replayable(&self, base: &Path) -> bool {
        match resume_parent(&self.path) {
            Ok(parent) => parent
                .as_deref()
                .is_some_and(|parent| same_path(parent, base)),
            Err(_) => true,
        }
    }

    pub(crate) fn matches_base(&self, base: &Path) -> bool {
        Self::matches_parent(&self.path, base)
    }

    pub(crate) fn matches_parent(path: &Path, base: &Path) -> bool {
        resume_parent(path).is_ok_and(|parent| {
            parent
                .as_deref()
                .is_some_and(|parent| same_path(parent, base))
        })
    }

    pub(crate) fn has_failed_prefix(&self) -> bool {
        has_failed_prefix(
            &self
                .family
                .with_added_extension("theorems")
                .join(&self.context),
        )
    }

    pub(crate) fn retained_failure(holbuild: &Path, source: &Source) -> bool {
        has_failed_prefix(&checkpoint_family(holbuild, source).with_added_extension("theorems"))
    }

    pub(crate) fn remove_descendants(&self) -> io::Result<()> {
        for suffix in ["theorems", "decls"] {
            let path = self.family.with_added_extension(suffix).join(&self.context);
            match fs::remove_dir_all(path) {
                Ok(()) => (),
                Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    pub(crate) fn place(&self, stored: &Path) -> io::Result<()> {
        self.place_with(|| place_heap(stored, &self.path))
    }

    pub(crate) fn place_shared(&self, family: &StateFamily, digest: &str) -> io::Result<()> {
        self.place_with(|| family.place(digest, &self.path))
    }

    fn place_with(&self, place: impl FnOnce() -> io::Result<()>) -> io::Result<()> {
        let marker = self.path.with_added_extension("ok");
        remove_if_present(&marker)?;
        place()?;
        write_atomic(&marker, &self.ok_text)
    }

    pub(crate) fn prepare_for_save(&self) -> io::Result<&str> {
        fs::create_dir_all(self.path.parent().unwrap_or(Path::new(".")))?;
        Ok(&self.ok_text)
    }
}

pub(crate) fn checkpoint_family(holbuild: &Path, source: &Source) -> PathBuf {
    holbuild
        .join("checkpoints")
        .join(&source.package.name)
        .join(&source.relative_path)
}

fn has_failed_prefix(path: &Path) -> bool {
    if path.is_dir() {
        return fs::read_dir(path).is_ok_and(|entries| {
            entries
                .flatten()
                .any(|entry| has_failed_prefix(&entry.path()))
        });
    }
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.ends_with("_failed_prefix.save.ok"))
        && path.with_extension("").is_file()
}

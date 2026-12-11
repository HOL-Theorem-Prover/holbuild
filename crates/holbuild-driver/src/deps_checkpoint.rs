use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::kv;
use crate::saved_state::resume_parent;
use crate::sources::Source;

pub(crate) struct DepsCheckpoint {
    pub(crate) path: PathBuf,
    ok_text: String,
}

impl DepsCheckpoint {
    pub(crate) fn new(holbuild: &Path, source: &Source, context: &str) -> Self {
        let path = holbuild
            .join("checkpoints")
            .join(&source.package.name)
            .join(format!("{}.deps", source.relative_path))
            .join(context)
            .join("deps_loaded.save");
        let ok_text = kv::render(&[
            "holbuild-checkpoint-ok-v2".to_owned(),
            "kind=deps_loaded".to_owned(),
            format!("deps_key={context}"),
        ]);
        Self { path, ok_text }
    }

    pub(crate) fn usable(&self, base: &Path) -> bool {
        fs::read_to_string(self.path.with_added_extension("ok"))
            .is_ok_and(|text| text == self.ok_text)
            && resume_parent(&self.path).is_ok_and(|parent| parent.as_deref() == Some(base))
    }

    pub(crate) fn prepare_for_save(&self) -> io::Result<&str> {
        fs::create_dir_all(self.path.parent().unwrap_or(Path::new(".")))?;
        Ok(&self.ok_text)
    }
}

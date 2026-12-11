use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::kv;
use crate::outputs::{TheoryPaths, hol_objs_copy, relocate_dat};
use crate::theory_keys::theory_digest;
use crate::theory_numbering::Numbering;

pub(crate) type OutlineView = BTreeMap<usize, Arc<Outline>>;

pub(crate) struct Outline {
    dir: tempfile::TempDir,
    logical: String,
    canonical_stem: String,
    files: Export,
    pub(crate) matches_installed: bool,
}

pub(crate) struct Export {
    pub(crate) sig: PathBuf,
    pub(crate) sml: PathBuf,
    pub(crate) dat: PathBuf,
    pub(crate) loads: Vec<String>,
}

impl Outline {
    pub(crate) fn publish(
        parent_dir: &Path,
        logical: &str,
        installed: &TheoryPaths,
        stage: &Path,
        emitted: Export,
        view: &OutlineView,
    ) -> io::Result<Self> {
        fs::create_dir_all(parent_dir)?;
        let dir = tempfile::tempdir_in(parent_dir)?;
        let paths = |ext: &str| dir.path().join(format!("{logical}.{ext}"));
        let files = Export {
            sig: paths("sig"),
            sml: paths("sml"),
            dat: paths("dat"),
            loads: emitted.loads,
        };
        fs::copy(&emitted.sig, &files.sig)?;
        fs::copy(&emitted.dat, &files.dat)?;
        let source = fs::read_to_string(&emitted.sml)?;
        let relocated = relocate_dat(source, &stage.join(format!("{logical}.dat")), &files.dat);
        fs::write(&files.sml, relocated)?;
        let mut loads = map_loads(view, files.loads.iter().cloned());
        loads.push(files.sml.display().to_string());
        fs::write(paths("ui"), kv::render(&[files.sig.to_string_lossy()]))?;
        fs::write(paths("uo"), kv::render(&loads))?;
        for path in [
            &files.sig,
            &files.sml,
            &files.dat,
            &paths("ui"),
            &paths("uo"),
        ] {
            let remapped = hol_objs_copy(path);
            fs::create_dir_all(dir.path().join(".hol/objs"))?;
            fs::hard_link(path, remapped)?;
        }
        let matches_installed =
            Export::installed(installed).is_ok_and(|real| files.check(&real).is_ok());
        Ok(Self {
            dir,
            logical: logical.to_owned(),
            canonical_stem: installed.sml.with_extension("").display().to_string(),
            files,
            matches_installed,
        })
    }

    pub(crate) fn check(&self, finished: &Export) -> Result<(), String> {
        self.files.check(finished)
    }

    pub(crate) fn stem(&self) -> String {
        self.dir.path().join(&self.logical).display().to_string()
    }
}

impl Export {
    pub(crate) fn installed(paths: &TheoryPaths) -> io::Result<Self> {
        let manifest = fs::read_to_string(&paths.theory_uo)?;
        let mut loads: Vec<_> = manifest
            .lines()
            .filter(|line| !line.is_empty())
            .map(str::to_owned)
            .collect();
        if loads.pop().as_deref() != Some(paths.sml.to_string_lossy().as_ref()) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "load manifest differs",
            ));
        }
        Ok(Self {
            sig: paths.sig.clone(),
            sml: paths.sml.clone(),
            dat: paths.dat.clone(),
            loads,
        })
    }

    fn check(&self, other: &Self) -> Result<(), String> {
        let source = read(&self.sml)?;
        let final_source = read(&other.sml)?;
        let digest = theory_digest(&source);
        if digest.is_none() || digest != theory_digest(&final_source) {
            return Err("digest differs".to_owned());
        }
        if read(&self.sig)? != read(&other.sig)? {
            return Err("signature differs".to_owned());
        }
        if self.loads != other.loads {
            return Err("load manifest differs".to_owned());
        }
        let outline = read(&self.dat)?;
        let finalized = read(&other.dat)?;
        if numbering(&outline)? != numbering(&finalized)? {
            return Err("theorem numbering differs".to_owned());
        }
        Ok(())
    }
}

pub(crate) fn map_loads(
    view: &OutlineView,
    loads: impl IntoIterator<Item = String>,
) -> Vec<String> {
    loads
        .into_iter()
        .map(|load| {
            view.values()
                .find(|outline| outline.canonical_stem == load)
                .map_or(load, |outline| outline.stem())
        })
        .collect()
}

fn read(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|_| format!("cannot read {}", path.display()))
}

fn numbering(text: &str) -> Result<Numbering<'_>, String> {
    Numbering::read(text).map_err(|error| error.to_string())
}

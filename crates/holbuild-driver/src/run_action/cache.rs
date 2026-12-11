use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::{ActionEvent, InlineBlob};

use crate::remote::{CacheBlob, CacheClient, CacheRead, RemoteAction};

use super::specs::RunSpec;

pub(crate) fn cached_run(
    cache: &CacheClient,
    key: &str,
    outputs: &[impl AsRef<str>],
) -> Result<bool> {
    let Some(action) = get(cache, key, outputs, false)? else {
        return Ok(false);
    };
    for blob in action.blobs {
        if !cache.head_blob(
            blob.digest(),
            CacheRead {
                required: true,
                revalidate: false,
            },
        )? {
            return Ok(false);
        }
    }
    Ok(true)
}

pub(super) fn fetch(
    cache: &CacheClient,
    dir: &Path,
    run: &RunSpec,
    outputs: &[String],
    required: bool,
) -> Result<bool> {
    let Some(action) = get(cache, &run.action.input_key, outputs, required)? else {
        return Ok(false);
    };
    let files = manifest_outputs(&action, &run.action.input_key)
        .context("run action manifest changed during restore")?;
    let (stage, final_dir) = stage(dir, run)?;
    for (output, blob) in files {
        if !cache.fetch_blob(blob.digest(), Some(blob.size()), &stage.path().join(output))? {
            return Ok(false);
        }
    }
    install(&stage, &final_dir)?;
    Ok(true)
}

pub(super) fn fetch_failed(
    cache: &CacheClient,
    dir: &Path,
    run: &RunSpec,
    event: &ActionEvent,
) -> Result<()> {
    let (stage, final_dir) = stage(dir, run)?;
    if let Some(sha) = &event.log_sha256 {
        let log = stage.path().join("LOG");
        let inline = event
            .log_inline
            .as_ref()
            .and_then(|hex| InlineBlob::from_hex(sha, hex).ok());
        if let Some(blob) = inline {
            fs::write(&log, blob.bytes())?;
        } else if !cache.fetch_blob(sha, None, &log).unwrap_or(false) {
            eprintln!(
                "holbuild: warning: could not fetch the log of failed run {}",
                run.action.theory
            );
        }
    }
    install(&stage, &final_dir)
}

fn get(
    cache: &CacheClient,
    key: &str,
    outputs: &[impl AsRef<str>],
    required: bool,
) -> Result<Option<RemoteAction>> {
    let accept = |action: &RemoteAction| {
        manifest_outputs(action, key)
            .is_some_and(|files| files.keys().copied().eq(outputs.iter().map(AsRef::as_ref)))
    };
    cache.get_action(
        key,
        CacheRead {
            required,
            revalidate: false,
        },
        accept,
    )
}

fn manifest_outputs<'a>(
    action: &'a RemoteAction,
    key: &str,
) -> Option<BTreeMap<&'a str, &'a CacheBlob>> {
    let mut lines = action.manifest.lines();
    if lines.next()? != "holbuild-cache-action-v4"
        || lines.next()?.strip_prefix("input_key=")? != key
        || lines.next()? != "kind=run"
    {
        return None;
    }
    let mut parent = false;
    let mut outputs = BTreeMap::new();
    for line in lines {
        if line.starts_with("parent ") && !parent {
            parent = true;
        } else {
            let (name, hash) = line.strip_prefix("blob output:")?.split_once(' ')?;
            let blob = action.blobs.iter().find(|blob| blob.digest() == hash)?;
            if outputs.insert(name, blob).is_some() {
                return None;
            }
        }
    }
    Some(outputs)
}

fn stage(dir: &Path, run: &RunSpec) -> Result<(tempfile::TempDir, PathBuf)> {
    let (package, theory) = run
        .action
        .theory
        .split_once(':')
        .context("run context has no package")?;
    let parent = dir.join(package);
    fs::create_dir_all(&parent)?;
    let stage = tempfile::Builder::new()
        .prefix(".fetch-")
        .tempdir_in(&parent)?;
    fs::write(
        stage.path().join("KEY"),
        format!("{}\n", run.action.input_key),
    )?;
    fs::write(
        stage.path().join("CONTEXT"),
        format!("{}\n", run.action.theory),
    )?;
    Ok((stage, parent.join(theory)))
}

fn install(stage: &tempfile::TempDir, final_dir: &Path) -> Result<()> {
    match fs::remove_dir_all(final_dir) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => bail!(error),
        _ => {}
    }
    fs::rename(stage.path(), final_dir)?;
    Ok(())
}

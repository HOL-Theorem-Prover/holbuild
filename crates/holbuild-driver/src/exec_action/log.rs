use std::fs;
use std::io::{self, Read as _, Seek as _, SeekFrom, Write as _};
use std::path::Path;

use anyhow::Result;
use holbuild_core::{
    ActionFailure, ActionResult, CacheClient, InlineBlob, ResultLog, ResultStatus, file_sha256,
};

use super::{Failure, cache_failure, fail, now_ms};

const MAX_INLINE_LOG: u64 = 64 * 1024;

pub(super) fn publish(
    inline: bool,
    required: bool,
    cache: &CacheClient,
    path: &Path,
    result: &mut ActionResult,
    outcome: Result<ResultStatus>,
) -> Result<ResultStatus> {
    result.phases_ms.insert("logstart".to_owned(), now_ms());
    let failure = outcome
        .as_ref()
        .err()
        .and_then(|error| error.downcast_ref::<Failure>());
    let final_failure = failure.is_some_and(|failure| failure.kind.is_final());
    if let Some(failure) = failure
        && let Ok(mut log) = fs::OpenOptions::new().append(true).open(path)
    {
        writeln!(log, "\nholbuild: exec-action failed: {failure}").ok();
    }
    let published = publish_log(cache, path, inline && final_failure);
    result.phases_ms.insert("logend".to_owned(), now_ms());
    match published {
        Ok(log) => {
            result.log = log;
            if result.log.is_none() {
                record_missing_log(result, required, failure, None)?;
            }
        }
        Err(error) => record_missing_log(result, required, failure, Some(&error))?,
    }
    outcome
}

fn record_missing_log(
    result: &mut ActionResult,
    required: bool,
    failure: Option<&Failure>,
    error: Option<&anyhow::Error>,
) -> Result<()> {
    let action_failure = failure.filter(|failure| failure.kind.is_final());
    let prefix = if let Some(failure) = action_failure {
        format!(
            "could not upload the build log of a {} failure",
            failure.kind
        )
    } else if required {
        "could not upload the required build log".to_owned()
    } else {
        "could not upload the action log".to_owned()
    };
    let message = error.map_or_else(|| prefix.clone(), |error| format!("{prefix}: {error:#}"));
    if required || action_failure.is_some() {
        let kind = error.map_or(ActionFailure::Publish, |error| {
            cache_failure(error, ActionFailure::Publish)
        });
        return Err(fail(kind, message));
    }
    if failure.is_none() {
        result.detail = Some(message);
    }
    Ok(())
}

fn publish_log(cache: &CacheClient, path: &Path, inline: bool) -> Result<Option<ResultLog>> {
    let truncated = shortened(path)?;
    let path = truncated
        .as_ref()
        .map_or(path, tempfile::NamedTempFile::path);
    let sha256 = file_sha256(path)?;
    if !cache.put_blob(&sha256, path)? {
        return Ok(None);
    }
    let size = fs::metadata(path)?.len();
    let inline = if inline && size <= MAX_INLINE_LOG {
        InlineBlob::new(fs::read(path)?)
            .ok()
            .filter(|blob| blob.sha256() == sha256)
    } else {
        None
    };
    Ok(Some(ResultLog {
        sha256,
        size: Some(size),
        inline,
    }))
}

fn shortened(path: &Path) -> Result<Option<tempfile::NamedTempFile>> {
    const HEAD: u64 = 16 << 20;
    const TAIL: u64 = 48 << 20;
    let mut source = fs::File::open(path)?;
    let size = source.metadata()?.len();
    if size <= HEAD + TAIL {
        return Ok(None);
    }
    let mut shortened = tempfile::NamedTempFile::new_in(path.parent().unwrap_or(Path::new(".")))?;
    io::copy(&mut (&mut source).take(HEAD), &mut shortened)?;
    let removed = size - HEAD - TAIL;
    write!(
        shortened,
        "\n... [holbuild: truncated {removed} bytes of {size}-byte build log] ...\n"
    )?;
    source.seek(SeekFrom::Start(size - TAIL))?;
    io::copy(&mut source.take(TAIL), &mut shortened)?;
    Ok(Some(shortened))
}

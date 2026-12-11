use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::OsStrExt as _;
use std::path::PathBuf;

use anyhow::{Result, bail};

use crate::cli::Invocation;

#[derive(Clone, Default)]
pub(crate) struct ActionEnvironment {
    tools: Option<PathBuf>,
    scratch: Vec<PathBuf>,
}

impl ActionEnvironment {
    pub(crate) fn read(invocation: &Invocation) -> Result<Self> {
        let values = |flag: &str| {
            invocation
                .options
                .try_get_many::<String>(flag)
                .ok()
                .flatten()
                .into_iter()
                .flatten()
        };
        let mut tools = None;
        for name in values("tool-cache") {
            if matches!(name.as_str(), "" | "." | "..")
                || !name
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
            {
                bail!(
                    "--tool-cache NAME takes letters, digits, '.', '_' and '-', not {}",
                    quote(name)
                );
            }
            let dir = invocation.cache_root()?.join("tool-cache").join(name);
            fs::create_dir_all(&dir)?;
            tools = Some(dir.canonicalize()?);
        }
        let paths = values("scratch-input")
            .map(|name| {
                let Ok(path) = PathBuf::from(name).canonicalize() else {
                    bail!("--scratch-input: no file {}", quote(name));
                };
                if !path.metadata()?.is_file() {
                    bail!("--scratch-input takes a regular file, not {}", quote(name));
                }
                Ok(path)
            })
            .collect::<Result<Vec<_>>>()?;
        validate_scratch_paths(&paths)?;
        Ok(Self {
            tools,
            scratch: paths,
        })
    }

    pub(crate) fn child_variables(&self) -> Vec<(OsString, OsString)> {
        let mut variables = vec![("HOLBUILD_STATEMENT_ERROR".into(), "1".into())];
        if let Some(tools) = &self.tools {
            variables.push((
                "HOLBUILD_TOOL_CACHE_DIR".into(),
                tools.as_os_str().to_owned(),
            ));
        }
        if let Some((first, rest)) = self.scratch.split_first() {
            let mut joined = first.as_os_str().to_owned();
            for path in rest {
                joined.push(":");
                joined.push(path);
            }
            variables.push(("HOLBUILD_SCRATCH_INPUT".into(), joined));
        }
        variables
    }
}

fn validate_scratch_paths(paths: &[PathBuf]) -> Result<()> {
    if paths.len() > 1
        && let Some(path) = paths
            .iter()
            .find(|path| path.as_os_str().as_bytes().contains(&b':'))
    {
        bail!(
            "--scratch-input given more than once takes no path with \":\": {}",
            quote(&path.to_string_lossy())
        );
    }
    Ok(())
}

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

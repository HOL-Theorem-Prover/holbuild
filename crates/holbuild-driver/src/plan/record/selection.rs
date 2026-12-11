use std::path::Path;

use anyhow::{Result, bail};
use holbuild_core::file_sha256;

use super::catalog::Catalog;
use super::format::Record;
use super::storage::Storage;
use crate::file_stamp::Stamp;
use crate::timing;

pub(super) struct Previous {
    pub(super) sliced: bool,
    pub(super) record: Record,
}

pub(super) enum Match {
    Found(Box<Previous>),
    Missing(String),
}

impl Match {
    pub(super) fn find(storage: &Storage, catalog: &Catalog, targets: &[usize]) -> Self {
        timing::value("plan.record", || {
            let path = storage.own();
            let reason = match inspect(storage, &path, catalog, targets) {
                Ok(Some(record)) => {
                    return Self::Found(Box::new(Previous {
                        sliced: false,
                        record,
                    }));
                }
                Ok(None) => "no plan record for these inputs".to_owned(),
                Err(error) => return Self::Missing(error.to_string()),
            };
            for path in storage.siblings() {
                if let Ok(Some(record)) = inspect(storage, &path, catalog, targets) {
                    return Self::Found(Box::new(Previous {
                        sliced: true,
                        record,
                    }));
                }
            }
            Self::Missing(reason)
        })
    }
}

fn inspect(
    storage: &Storage,
    path: &Path,
    catalog: &Catalog,
    targets: &[usize],
) -> Result<Option<Record>> {
    let Some(record) = Storage::read(path)? else {
        return Ok(None);
    };
    catalog.matches(&record)?;
    if targets
        .iter()
        .any(|target| !record.nodes.contains_key(target))
    {
        return Ok(None);
    }
    for path in &record.generator_files {
        let Some(file) = record.files.get(path) else {
            bail!("a generator's file changed: {}", path.display());
        };
        let stamp =
            Stamp::read(path).map_err(|_| anyhow::anyhow!("file vanished: {}", path.display()))?;
        if file.racy || stamp != file.stamp {
            let hash =
                file_sha256(path).map_err(|_| anyhow::anyhow!("cannot read {}", path.display()))?;
            if hash != file.hash {
                bail!("a generator's file changed: {}", path.display());
            }
        }
    }
    if path == storage.own() && targets != record.roots {
        bail!("recorded targets changed");
    }
    Ok(Some(record))
}

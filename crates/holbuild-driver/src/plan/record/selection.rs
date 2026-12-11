use std::path::Path;

use anyhow::{Result, bail};

use super::catalog::Catalog;
use super::files::Files;
use super::format::Record;
use super::storage::Storage;
use crate::project::Inventory;
use crate::sources::Source;
use crate::timing;

pub(super) struct Previous {
    pub(super) sliced: bool,
    pub(super) record: Record,
}

pub(super) struct Restored {
    pub(super) sources: Vec<Source>,
    pub(super) targets: Vec<usize>,
    pub(super) catalog: Catalog,
    pub(super) files: Files,
    pub(super) previous: Previous,
}

pub(super) enum Match {
    Found(Box<Restored>),
    Missing(String),
}

pub(super) struct Lookup<'a, F> {
    pub(super) inventory: &'a Inventory,
    pub(super) start: i128,
    pub(super) resolve: F,
}

impl<F: Fn(&[Source]) -> Result<Vec<usize>>> Lookup<'_, F> {
    pub(super) fn find(&self, storage: &Storage) -> Match {
        timing::value("plan.record", || {
            let reason = match self.inspect(&storage.own(), false) {
                Ok(Some(restored)) => return Match::Found(Box::new(restored)),
                Ok(None) => "no plan record for these inputs".to_owned(),
                Err(error) => return Match::Missing(error.to_string()),
            };
            for path in storage.siblings() {
                if let Ok(Some(restored)) = self.inspect(&path, true) {
                    return Match::Found(Box::new(restored));
                }
            }
            Match::Missing(reason)
        })
    }

    fn inspect(&self, path: &Path, sliced: bool) -> Result<Option<Restored>> {
        let Some(record) = Storage::read(path)? else {
            return Ok(None);
        };
        let (catalog, sources) = Catalog::restore(self.inventory, &record, self.start)?;
        let targets = match (self.resolve)(&sources) {
            Ok(targets) => targets,
            Err(error) if !sliced => return Err(error),
            Err(_) => return Ok(None),
        };
        if targets
            .iter()
            .any(|target| !record.nodes.contains_key(target))
        {
            return Ok(None);
        }
        if !sliced && targets != record.roots {
            bail!("recorded targets changed");
        }
        let mut files = Files::new(self.start);
        files.restore(&record)?;
        Ok(Some(Restored {
            previous: Previous { sliced, record },
            sources,
            targets,
            catalog,
            files,
        }))
    }
}

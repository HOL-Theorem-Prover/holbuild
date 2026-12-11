use std::collections::BTreeSet;

use anyhow::Result;

use crate::remote::BatchOutcome;
use crate::sources::Kind;
use crate::theory_cache::TheoryCache;
use crate::theory_specs::SpecExport;

const MAX_RESUBMISSIONS: usize = 32;

#[derive(Default)]
pub(super) struct Recovery {
    attempts: usize,
    theories: BTreeSet<String>,
    retried_blob: bool,
}

impl Recovery {
    pub(super) fn retry_batch(
        &mut self,
        batch: &BatchOutcome,
        specs: &SpecExport<'_>,
        cache: &TheoryCache<'_>,
    ) -> Result<bool> {
        let Some(verdict) = &batch.verdict else {
            return Ok(false);
        };
        let Some(reason) = verdict
            .failure
            .as_deref()
            .filter(|reason| self.note(reason))
        else {
            return Ok(false);
        };
        if batch.actions().any(|action| {
            action
                .failure_detail
                .as_deref()
                .is_some_and(|detail| detail.contains("does not match its parents"))
        }) {
            let seeds = specs
                .keys
                .iter()
                .enumerate()
                .filter_map(|(index, key)| {
                    named(reason, "theory ")
                        .any(|missing| key == missing)
                        .then_some(index)
                })
                .collect();
            for index in specs.dependent_cone(&seeds) {
                if specs.plan.nodes[index].source.kind == Kind::TheoryScript {
                    self.theories.insert(specs.keys[index].clone());
                }
            }
        }
        let count = self.theories.len();
        let suffix = if count == 0 {
            String::new()
        } else {
            format!(" with {count} theories rebuilt or rechecked")
        };
        for key in &self.theories {
            cache.forget_input(key)?;
        }
        let reason = batch.verdict_message(verdict);
        eprintln!("holbuild: remote execution: {reason}; resubmitting{suffix}");
        Ok(true)
    }

    fn note(&mut self, reason: &str) -> bool {
        if self.attempts == MAX_RESUBMISSIONS {
            return false;
        }
        let Some((_, missing)) = reason.split_once("resubmit: ") else {
            return false;
        };
        let mut novel = false;
        for key in named(missing, "theory ") {
            novel |= self.theories.insert(key.to_owned());
        }
        if !self.retried_blob && named(missing, "blob ").next().is_some() {
            self.retried_blob = true;
            novel = true;
        }
        self.attempts += usize::from(novel);
        novel
    }

    pub(super) fn retried(&self) -> bool {
        self.attempts != 0
    }

    pub(super) fn theories(&self) -> &BTreeSet<String> {
        &self.theories
    }
}

fn named<'a>(message: &'a str, kind: &'a str) -> impl Iterator<Item = &'a str> {
    message.split(kind).skip(1).filter_map(|suffix| {
        let length = suffix.bytes().take_while(u8::is_ascii_hexdigit).count();
        (length == 64).then(|| &suffix[..length])
    })
}

#[cfg(test)]
mod tests {
    use super::{MAX_RESUBMISSIONS, Recovery};

    #[test]
    fn resubmission_requires_new_missing_input_and_has_an_attempt_limit() {
        let mut recovery = Recovery::default();
        let blob = format!("resubmit: blob {:064x}", 0);
        assert!(recovery.note(&blob));
        assert!(!recovery.note(&format!("resubmit: blob {:064x}", 1)));
        assert!(!recovery.note("resubmit: theory abcdef"));
        assert!(!recovery.note("proof failed"));
        for index in 1..MAX_RESUBMISSIONS {
            let reason = format!("resubmit: theory {index:064x}");
            assert!(recovery.note(&reason));
            assert!(!recovery.note(&reason));
        }
        assert!(!recovery.note(&format!("resubmit: theory {MAX_RESUBMISSIONS:064x}")));
        assert_eq!(recovery.theories().len(), MAX_RESUBMISSIONS - 1);
    }
}

use std::collections::BTreeSet;

use crate::remote::BatchOutcome;

const MAX_RESUBMISSIONS: usize = 32;

#[derive(Default)]
pub(super) struct Recovery {
    attempts: usize,
    theories: BTreeSet<String>,
    retried_blob: bool,
}

impl Recovery {
    pub(super) fn retry_batch(&mut self, batch: &BatchOutcome) -> bool {
        let Some(verdict) = &batch.verdict else {
            return false;
        };
        if !verdict
            .failure
            .as_deref()
            .is_some_and(|reason| self.note(reason))
        {
            return false;
        }
        let reason = batch.verdict_message(verdict);
        eprintln!("holbuild: remote execution: {reason}; resubmitting");
        true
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

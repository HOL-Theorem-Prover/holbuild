use std::collections::{HashMap, HashSet};
use std::fmt;
use std::str::FromStr;

use super::{record_body, require_sha256};
use crate::{remote_action_key, sha256_hex};

const HEADER: &str = "holbuild-action-batch-v1";
const INLINE_MAX_BYTES: usize = 64 * 1024;
const INLINE_MAX_BLOBS: usize = 4;

/// An action and the addresses the coordinator uses for its spec and result.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BatchAction {
    pub input_key: String,
    pub ac_key: String,
    pub spec_sha256: String,
    pub theory: String,
}

impl BatchAction {
    /// Derives the remote action address from the input key.
    #[must_use]
    pub fn new(input_key: String, spec_sha256: String, theory: String) -> Self {
        let ac_key = remote_action_key(&input_key);
        Self {
            input_key,
            ac_key,
            spec_sha256,
            theory,
        }
    }

    fn parse(input_key: &str, ac_key: &str, spec: &str, theory: &str) -> Result<Self, String> {
        require_sha256("input key", input_key)?;
        require_sha256("ac key", ac_key)?;
        require_sha256("spec sha256", spec)?;
        let valid_theory = theory.split_once(':').is_some_and(|(package, name)| {
            !package.is_empty() && !name.is_empty() && !theory.chars().any(char::is_whitespace)
        });
        if !valid_theory {
            return Err(format!("bad theory: {theory:?}"));
        }
        Ok(Self {
            input_key: input_key.to_owned(),
            ac_key: ac_key.to_owned(),
            spec_sha256: spec.to_owned(),
            theory: theory.to_owned(),
        })
    }
}

/// An action waits for this parent in the same submission.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BatchEdge {
    pub input_key: String,
    pub parent: String,
}

/// An inline file that a worker may take from a claim instead of the cache.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InlineBlob {
    sha256: String,
    bytes: Vec<u8>,
}

impl InlineBlob {
    /// # Errors
    /// Returns an error when the file exceeds the inline size limit.
    pub fn new(bytes: Vec<u8>) -> Result<Self, String> {
        if bytes.len() > INLINE_MAX_BYTES {
            return Err(format!("inline content exceeds {INLINE_MAX_BYTES} bytes"));
        }
        Ok(Self {
            sha256: sha256_hex(&bytes),
            bytes,
        })
    }

    /// # Errors
    /// Returns an error for malformed, oversized or digest-mismatched content.
    pub fn from_hex(sha256: &str, content: &str) -> Result<Self, String> {
        require_sha256("inline sha256", sha256)?;
        if content.len() > INLINE_MAX_BYTES * 2
            || !content
                .bytes()
                .all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Err("bad inline content".to_owned());
        }
        let blob = Self::new(hex::decode(content).map_err(|_| "bad inline content")?)?;
        if blob.sha256 != sha256 {
            return Err(format!("inline content does not hash to {sha256}"));
        }
        Ok(blob)
    }

    #[must_use]
    pub fn sha256(&self) -> &str {
        &self.sha256
    }

    #[must_use]
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
}

/// An ordered submission to the remote-execution coordinator.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BatchSubmission {
    pub actions: Vec<BatchAction>,
    pub edges: Vec<BatchEdge>,
    pub inline: Vec<InlineBlob>,
}

impl fmt::Display for BatchSubmission {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(out, "{HEADER}")?;
        let mut parents: HashMap<&str, Vec<&str>> = HashMap::new();
        for edge in &self.edges {
            parents
                .entry(&edge.input_key)
                .or_default()
                .push(&edge.parent);
        }
        for action in &self.actions {
            let BatchAction {
                input_key,
                ac_key,
                spec_sha256,
                theory,
            } = action;
            writeln!(out, "action {input_key} {ac_key} {spec_sha256} {theory}")?;
            if let Some(keys) = parents.get(input_key.as_str()) {
                for parent in keys {
                    writeln!(out, "edge {input_key} {parent}")?;
                }
            }
        }
        for blob in &self.inline {
            writeln!(out, "inline {} {}", blob.sha256, hex::encode(blob.bytes()))?;
        }
        Ok(())
    }
}

impl FromStr for BatchSubmission {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        let mut batch = Self::default();
        let mut keys = HashSet::new();
        for line in record_body(text, HEADER)?.filter(|line| !line.is_empty()) {
            let words: Vec<_> = line.split(' ').collect();
            match words.as_slice() {
                ["action", key, ac, spec, theory] => {
                    if !keys.insert(*key) {
                        return Err(format!("duplicate action {key}"));
                    }
                    batch
                        .actions
                        .push(BatchAction::parse(key, ac, spec, theory)?);
                }
                ["edge", key, parent] => batch.edges.push(BatchEdge {
                    input_key: (*key).to_owned(),
                    parent: (*parent).to_owned(),
                }),
                ["inline", hash, hex] => batch.push_inline(InlineBlob::from_hex(hash, hex)?)?,
                _ => return Err(format!("bad batch line: {line:?}")),
            }
        }
        if !batch.inline.is_empty() && batch.actions.len() != 1 {
            return Err("inline files ride only with a batch of one action".to_owned());
        }
        validate_edges(&keys, &batch.edges)?;
        Ok(batch)
    }
}

impl BatchSubmission {
    fn push_inline(&mut self, blob: InlineBlob) -> Result<(), String> {
        if self
            .inline
            .iter()
            .any(|existing| existing.sha256 == blob.sha256)
        {
            return Err(format!("duplicate inline {}", blob.sha256));
        }
        if self.inline.len() == INLINE_MAX_BLOBS {
            return Err(format!("more than {INLINE_MAX_BLOBS} inline files"));
        }
        self.inline.push(blob);
        Ok(())
    }
}

fn validate_edges(keys: &HashSet<&str>, edges: &[BatchEdge]) -> Result<(), String> {
    let mut remaining: HashMap<_, usize> = keys.iter().map(|&key| (key, 0)).collect();
    let mut children: HashMap<&str, HashSet<&str>> = HashMap::new();
    for edge in edges {
        let (key, parent) = (edge.input_key.as_str(), edge.parent.as_str());
        let Some(count) = remaining
            .get_mut(key)
            .filter(|_| key != parent && keys.contains(parent))
        else {
            return Err(format!(
                "edge {key} {parent} does not join two actions of the batch"
            ));
        };
        if !children.entry(parent).or_default().insert(key) {
            return Err("duplicate edge".to_owned());
        }
        *count += 1;
    }
    let mut ready: Vec<_> = remaining
        .iter()
        .filter_map(|(&key, &count)| (count == 0).then_some(key))
        .collect();
    let mut visited = 0;
    while let Some(key) = ready.pop() {
        visited += 1;
        for &child in children.get(key).into_iter().flatten() {
            let count = remaining
                .get_mut(child)
                .ok_or("unknown action in edge graph")?;
            *count -= 1;
            if *count == 0 {
                ready.push(child);
            }
        }
    }
    if visited != keys.len() {
        return Err("the edges form a cycle".to_owned());
    }
    Ok(())
}

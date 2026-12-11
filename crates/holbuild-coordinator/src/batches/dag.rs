use std::collections::HashMap;

use fixedbitset::FixedBitSet;
use holbuild_core::{BatchEdge, BatchSubmission};

#[derive(Default)]
pub(crate) struct Priority {
    pub(super) parents: i32,
    pub(crate) depth: i32,
    pub(crate) descendants: i32,
}

pub(super) fn priorities(batch: &BatchSubmission) -> Vec<Priority> {
    priorities_for(
        batch.actions.iter().map(|action| action.input_key.as_str()),
        &batch.edges,
    )
    .expect("validated batch is acyclic")
}

pub(crate) fn priorities_for<'a>(
    keys: impl Iterator<Item = &'a str>,
    edges: &[BatchEdge],
) -> Option<Vec<Priority>> {
    let offsets: HashMap<_, _> = keys.enumerate().map(|(index, key)| (key, index)).collect();
    let mut children = vec![Vec::new(); offsets.len()];
    let mut parents = vec![Vec::new(); offsets.len()];
    for BatchEdge { input_key, parent } in edges {
        let (child, parent) = (offsets[input_key.as_str()], offsets[parent.as_str()]);
        children[parent].push(child);
        parents[child].push(parent);
    }
    let mut processing: Vec<_> = children.iter().map(Vec::len).collect();
    let mut ready: Vec<_> = processing
        .iter()
        .enumerate()
        .filter_map(|(index, count)| (*count == 0).then_some(index))
        .collect();
    let mut priorities: Vec<_> = parents
        .iter()
        .map(|parents| Priority {
            parents: count(parents.len()),
            ..Priority::default()
        })
        .collect();
    let mut descendants = vec![FixedBitSet::new(); offsets.len()];
    let mut visited = 0;
    while let Some(node) = ready.pop() {
        visited += 1;
        let mut reached = FixedBitSet::new();
        let mut depth = 0;
        for &child in &children[node] {
            reached.grow(child + 1);
            reached.insert(child);
            reached.union_with(&descendants[child]);
            depth = depth.max(priorities[child].depth + 1);
        }
        priorities[node].depth = depth;
        priorities[node].descendants = count(reached.count_ones(..));
        descendants[node] = reached;
        for &parent in &parents[node] {
            processing[parent] -= 1;
            if processing[parent] == 0 {
                ready.push(parent);
            }
        }
    }
    (visited == offsets.len()).then_some(priorities)
}

fn count(value: usize) -> i32 {
    i32::try_from(value).expect("a bounded HTTP body cannot contain more than i32::MAX actions")
}

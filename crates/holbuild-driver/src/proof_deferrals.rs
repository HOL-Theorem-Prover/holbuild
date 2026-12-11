use std::collections::{BTreeMap, BTreeSet};
use std::ops::Range;

use crate::delimiters::comment_end;
use crate::prelude::sml_string;
use crate::proof_analysis::Proof;

pub(crate) struct Deferrals(BTreeMap<usize, Deferral>);

enum Deferral {
    Proof(usize),
    Group {
        id: usize,
        labels: Vec<String>,
        resumes: usize,
    },
    Resume {
        theorem: String,
        label: String,
    },
}

struct Group<'a> {
    theorem: &'a str,
    span: Range<usize>,
    labels: Vec<&'a str>,
    resumes: usize,
}

const LOOKUPS: [&str; 7] = [
    "lookup_suspension",
    "lookup_resumption",
    "resume",
    "prim_resume",
    "set_suspended_goal",
    "prim_set_suspended_goal",
    "finalise_suspended_thm",
];

impl Deferrals {
    pub(crate) fn new<'a>(source: &'a str, proofs: &[&'a Proof], allow_groups: bool) -> Self {
        let blanked = blank_comments_and_strings(source);
        let resumed: BTreeSet<_> = proofs
            .iter()
            .filter(|proof| proof.kind == "resume")
            .map(|proof| theorem_name(proof))
            .collect();
        let local: BTreeSet<_> = proofs
            .iter()
            .filter(|proof| proof.position.local)
            .map(|proof| theorem_name(proof))
            .filter(|theorem| resumed.contains(theorem))
            .collect();
        let suspending = top_level_helpers(&blanked, |body| {
            mentions_start(body, "suspend") || mentions_start(body, "cheat")
        });
        let groups = if allow_groups {
            separate_groups(source, &blanked, proofs, &resumed, &suspending, &local)
        } else {
            Vec::new()
        };
        let mut deferrals = BTreeMap::new();
        let mut id = 0;
        for proof in proofs {
            let theorem = theorem_name(proof);
            if proof.position.local || local.contains(theorem) {
                continue;
            }
            if let Some(group) = groups.iter().find(|group| group.theorem == theorem) {
                let mode = if proof.kind == "resume" {
                    let Some(label) = resume_label(proof) else {
                        continue;
                    };
                    Deferral::Resume {
                        theorem: theorem.to_owned(),
                        label: label.to_owned(),
                    }
                } else {
                    let mode = Deferral::Group {
                        id,
                        labels: group.labels.iter().copied().map(str::to_owned).collect(),
                        resumes: group.resumes,
                    };
                    id += 1;
                    mode
                };
                deferrals.insert(proof.position.start, mode);
            } else if can_defer(source, proof, &resumed, &suspending) {
                deferrals.insert(proof.position.start, Deferral::Proof(id));
                id += 1;
            }
        }
        Self(deferrals)
    }

    pub(crate) fn call(&self, proof: &Proof, steps: bool) -> Option<String> {
        let steps = if steps { "_steps" } else { "" };
        let name = sml_string(&proof.position.name);
        let call = match self.0.get(&proof.position.start)? {
            Deferral::Proof(id) => format!("defer{steps} {id} {name}"),
            Deferral::Group {
                id,
                labels,
                resumes,
            } => {
                let labels = labels
                    .iter()
                    .map(|label| sml_string(label))
                    .collect::<Vec<_>>()
                    .join(", ");
                format!("defer_group{steps} {id} {name} [{labels}] {resumes}")
            }
            Deferral::Resume { theorem, label } => {
                format!(
                    "defer_resume{steps} {} {}",
                    sml_string(theorem),
                    sml_string(label)
                )
            }
        };
        Some(format!("HolbuildDeferred.{call}"))
    }

    pub(crate) fn splice(&self, text: &str, proofs: &[Proof]) -> String {
        let mut rendered = String::new();
        let mut offset = 0;
        for proof in proofs {
            if let Some(call) = self.call(proof, false) {
                let range = proof.position.tactic.clone();
                rendered.push_str(&text[offset..range.start]);
                rendered.push_str(&call);
                rendered.push_str(" (fn () => (");
                rendered.push_str(&text[range.clone()]);
                rendered.push_str("))");
                offset = range.end;
            }
        }
        rendered.push_str(&text[offset..]);
        rendered
    }
}

fn theorem_name(proof: &Proof) -> &str {
    let name = &proof.position.name;
    if proof.kind == "resume" {
        return name.split_once('[').map_or(name.as_str(), |(name, _)| name);
    }
    name
}

fn resume_label(proof: &Proof) -> Option<&str> {
    proof.position.name.split_once('[')?.1.strip_suffix(']')
}

fn uses_smlname(source: &str, proof: &Proof) -> bool {
    proof.kind == "resume"
        && source[proof.position.start..proof.position.tactic.start]
            .split_once('[')
            .is_some_and(|(_, attrs)| mentions_start(attrs, "smlname"))
}

fn can_defer(
    source: &str,
    proof: &Proof,
    resumed: &BTreeSet<&str>,
    suspending: &BTreeSet<&str>,
) -> bool {
    let tactic = &proof.position.tactic_text;
    (proof.kind == "theorem" && !resumed.contains(proof.position.name.as_str())
        || proof.kind == "resume"
            && !suspending
                .iter()
                .any(|name| mentions_identifier(tactic, name)))
        && !uses_smlname(source, proof)
        && !mentions_start(tactic, "cheat")
        && !mentions_start(tactic, "suspend")
}

fn separate_groups<'a>(
    source: &str,
    blanked: &str,
    proofs: &[&'a Proof],
    resumed: &BTreeSet<&str>,
    suspending: &BTreeSet<&str>,
    local: &BTreeSet<&str>,
) -> Vec<Group<'a>> {
    let lookup = top_level_helpers(blanked, |body| {
        LOOKUPS.iter().any(|name| mentions_identifier(body, name))
    });
    let mut groups: Vec<_> = proofs
        .iter()
        .copied()
        .filter(|proof| {
            let name = proof.position.name.as_str();
            proof.kind == "theorem" && resumed.contains(name) && !local.contains(name)
        })
        .filter_map(|proof| group(source, blanked, proof, proofs, &lookup))
        .collect();
    loop {
        let grouped: BTreeSet<_> = groups.iter().map(|group| group.theorem).collect();
        let mut outside = blanked.as_bytes().to_vec();
        for proof in proofs
            .iter()
            .filter(|proof| grouped.contains(theorem_name(proof)))
        {
            outside[proof.position.tactic.clone()].fill(b' ');
        }
        let outside = String::from_utf8(outside).expect("only complete source spans are blanked");
        let before = groups.len();
        groups.retain(|group| {
            let span = &outside[group.span.clone()];
            !mentions_start(span, "suspend")
                && !suspending
                    .iter()
                    .any(|name| mentions_identifier(span, name))
                && !proofs.iter().any(|proof| {
                    let name = proof.position.name.as_str();
                    proof.kind == "theorem"
                        && proof.position.start > group.span.start
                        && group.span.contains(&proof.position.start)
                        && resumed.contains(name)
                        && !grouped.contains(name)
                })
        });
        if before == groups.len() {
            return groups;
        }
    }
}

fn group<'a>(
    source: &str,
    blanked: &str,
    theorem: &'a Proof,
    proofs: &[&'a Proof],
    lookup: &BTreeSet<&str>,
) -> Option<Group<'a>> {
    let position = &theorem.position;
    let name = position.name.as_str();
    let end = finalise_end(blanked, name, position.start)?;
    let span = position.start..end;
    let body = &blanked[span.clone()];
    if proofs
        .iter()
        .filter(|proof| proof.kind == "theorem" && proof.position.name == name)
        .count()
        != 1
        || LOOKUPS
            .iter()
            .chain(lookup.iter())
            .any(|name| mentions_identifier(body, name))
        || mentions_start(&position.tactic_text, "cheat")
    {
        return None;
    }
    let members: Vec<_> = proofs
        .iter()
        .copied()
        .filter(|proof| proof.kind == "resume" && theorem_name(proof) == name)
        .collect();
    let mut labels = Vec::new();
    for proof in &members {
        if proof.position.start <= position.start
            || !span.contains(&proof.position.start)
            || uses_smlname(source, proof)
            || mentions_start(&proof.position.tactic_text, "cheat")
        {
            return None;
        }
        let label = resume_label(proof)?;
        if !labels.contains(&label) {
            labels.push(label);
        }
    }
    let mut positions = identifier_positions(body, name);
    positions.next()?;
    let header_only = positions.map(|at| span.start + at).all(|at| {
        at == end - name.len()
            || members
                .iter()
                .any(|proof| (proof.position.start..proof.position.tactic.start).contains(&at))
    });
    header_only.then_some(Group {
        theorem: name,
        span,
        labels,
        resumes: members.len(),
    })
}

fn finalise_end(source: &str, name: &str, start: usize) -> Option<usize> {
    source[start..]
        .match_indices("Finalise")
        .find_map(|(offset, word)| {
            let at = start + offset;
            let after = &source[at + word.len()..];
            let trimmed = after.trim_ascii_start();
            let rest = trimmed.strip_prefix(name)?;
            (source
                .as_bytes()
                .get(at.wrapping_sub(1))
                .is_none_or(|byte| *byte == b'\n')
                && trimmed.len() < after.len()
                && rest.bytes().next().is_none_or(|byte| !identifier(byte)))
            .then_some(source.len() - rest.len())
        })
}

fn identifier(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\'')
}

fn start_positions<'a>(text: &'a str, word: &'a str) -> impl Iterator<Item = usize> + 'a {
    text.match_indices(word).filter_map(|(index, _)| {
        text.as_bytes()
            .get(index.wrapping_sub(1))
            .is_none_or(|byte| !identifier(*byte))
            .then_some(index)
    })
}

fn identifier_positions<'a>(text: &'a str, word: &'a str) -> impl Iterator<Item = usize> + 'a {
    start_positions(text, word).filter(|start| {
        text.as_bytes()
            .get(start + word.len())
            .is_none_or(|byte| !identifier(*byte))
    })
}

fn mentions_start(text: &str, word: &str) -> bool {
    start_positions(text, word).next().is_some()
}

fn mentions_identifier(text: &str, word: &str) -> bool {
    identifier_positions(text, word).next().is_some()
}

const DECLARATIONS: [&str; 29] = [
    "fun",
    "val",
    "and",
    "local",
    "in",
    "end",
    "open",
    "structure",
    "signature",
    "functor",
    "type",
    "datatype",
    "exception",
    "infix",
    "infixl",
    "infixr",
    "nonfix",
    "Theorem",
    "Triviality",
    "Resume",
    "Finalise",
    "Definition",
    "Datatype",
    "Inductive",
    "CoInductive",
    "Overload",
    "Type",
    "Proof",
    "QED",
];

fn top_level_helpers(blanked: &str, mentions: impl Fn(&str) -> bool) -> BTreeSet<&str> {
    let declarations: Vec<_> = blanked
        .split_inclusive('\n')
        .scan(0, |offset, line| {
            let at = *offset;
            *offset += line.len();
            Some((
                at,
                line.split(|c: char| !c.is_ascii() || !identifier(c as u8))
                    .next()
                    .unwrap_or(""),
            ))
        })
        .filter(|(_, key)| DECLARATIONS.contains(key) || matches!(*key, "Termination" | "End"))
        .chain([(blanked.len(), "")])
        .collect();
    let definitions: Vec<_> = declarations
        .windows(2)
        .filter_map(|pair| {
            let [(start, kind), (end, _)] = pair else {
                return None;
            };
            if !matches!(*kind, "fun" | "val" | "and") {
                return None;
            }
            let body = &blanked[*start..*end];
            let mut tokens = body.split_ascii_whitespace().skip(1);
            let name = tokens.next()?;
            let name = if name == "rec" { tokens.next()? } else { name };
            let stop = name
                .bytes()
                .position(|byte| !identifier(byte))
                .unwrap_or(name.len());
            let name = &name[..stop];
            (!name.is_empty() && name != "_").then_some((name, body))
        })
        .collect();
    let mut helpers: BTreeSet<&str> = BTreeSet::new();
    loop {
        let related: Vec<_> = definitions
            .iter()
            .copied()
            .filter_map(|(name, body)| {
                (!helpers.contains(name)
                    && (mentions(body)
                        || helpers
                            .iter()
                            .any(|helper| mentions_identifier(body, helper))))
                .then_some(name)
            })
            .collect();
        if related.is_empty() {
            return helpers;
        }
        helpers.extend(related);
    }
}

fn blank_comments_and_strings(source: &str) -> String {
    let bytes = source.as_bytes();
    let mut blanked = bytes.to_vec();
    let mut i = 0;
    while i < bytes.len() {
        let stop = match bytes[i..] {
            [b'(', b'*', ..] => comment_end(bytes, i + 2),
            [b'"', ..] => string_end(bytes, i + 1),
            _ => {
                i += 1;
                continue;
            }
        };
        for byte in &mut blanked[i..stop] {
            if *byte != b'\n' {
                *byte = b' ';
            }
        }
        i = stop;
    }
    String::from_utf8(blanked).expect("only complete comments and strings are blanked")
}

fn string_end(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() {
        match bytes[i..] {
            [b'"', ..] => return i + 1,
            [b'\\', next, ..] if next.is_ascii_whitespace() => {
                i += bytes[i + 1..]
                    .iter()
                    .position(|byte| *byte == b'\\')
                    .map_or(bytes.len() - i, |gap| gap + 2);
            }
            [b'\\', _, ..] => i += 2,
            _ => i += 1,
        }
    }
    bytes.len()
}

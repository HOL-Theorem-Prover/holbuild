use anyhow::{Result, bail};

use crate::analysis::Facts;

use super::super::{Load, Reason, Resolved, ResolvedFact};
use super::format::{items, split_items, text};

pub(super) struct Edges {
    pub(super) declared: String,
    pub(super) external: String,
    pub(super) resolved: String,
}

impl Edges {
    pub(super) fn encode(symbolic: &[ResolvedFact], deps: &Facts) -> Result<Self> {
        let extracted = deps.loads.len() + deps.mentions.len();
        let declared = symbolic[extracted..]
            .iter()
            .map(|edge| Ok(format!("{}\x03{}", text(&edge.name)?, edge.reason.label())))
            .collect::<Result<Vec<_>>>()?;
        let mut external = String::new();
        let mut resolved = Vec::new();
        for (index, edge) in symbolic.iter().enumerate() {
            external.push(edge.matches.iter().find_map(external_code).unwrap_or('-'));
            resolved.extend(edge.nodes().map(|target| format!("{index}\x03{target}")));
        }
        Ok(Self {
            declared: items(&declared),
            external,
            resolved: items(&resolved),
        })
    }

    pub(super) fn decode(
        declarations: &str,
        external: &str,
        resolved: &str,
        deps: &Facts,
    ) -> Result<Vec<ResolvedFact>> {
        let mut edges = symbolic(deps, declarations)?;
        if external.len() != edges.len() {
            bail!("external edges");
        }
        for (kind, edge) in external.bytes().zip(&mut edges) {
            let load = match kind {
                b'-' | b'i' => continue,
                b't' => Load::Theory(edge.name.clone()),
                b'l' => Load::Library(edge.name.clone()),
                _ => bail!("external edge kind"),
            };
            edge.matches.push(Resolved::External(load));
        }
        for item in split_items(resolved) {
            let (position, target) = item
                .split_once('\x03')
                .ok_or_else(|| anyhow::anyhow!("resolved edge"))?;
            let edge = edges
                .get_mut(position.parse::<usize>()?)
                .ok_or_else(|| anyhow::anyhow!("resolved edge"))?;
            edge.matches.push(Resolved::Source(target.parse()?));
        }
        Ok(edges)
    }
}

fn external_code(edge: &Resolved) -> Option<char> {
    match edge {
        Resolved::External(Load::Theory(_)) => Some('t'),
        Resolved::External(Load::Library(_)) => Some('l'),
        Resolved::External(Load::Node(_)) | Resolved::Source(_) => None,
    }
}

fn symbolic(deps: &Facts, declared: &str) -> Result<Vec<ResolvedFact>> {
    let extracted = [
        (Reason::ExtractedLoad, &deps.loads),
        (Reason::Mention, &deps.mentions),
    ];
    let mut edges: Vec<_> = extracted
        .into_iter()
        .flat_map(|(reason, names)| {
            names.iter().map(move |name| ResolvedFact {
                reason,
                name: name.clone(),
                matches: Vec::new(),
            })
        })
        .collect();
    for spec in split_items(declared) {
        let (name, reason) = spec
            .split_once('\x03')
            .ok_or_else(|| anyhow::anyhow!("declared dependency"))?;
        let reason = match reason {
            "declared-dependency" => Reason::DeclaredDependency,
            "declared-load" => Reason::DeclaredLoad,
            "extra-input" => Reason::ExtraInput,
            "signature-companion" => Reason::Companion,
            _ => bail!("dependency reason"),
        };
        edges.push(ResolvedFact {
            reason,
            name: name.to_owned(),
            matches: Vec::new(),
        });
    }
    Ok(edges)
}

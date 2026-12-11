use std::ops::Range;
use std::path::Path;

use anyhow::{Result, bail};

use crate::analysis::{Analysis, split, unescape};
use crate::cancellation::Cancellation;

pub(crate) struct ProofIr {
    pub(crate) steps: String,
    pub(crate) factories: String,
}

pub(crate) struct Proof {
    pub(crate) kind: String,
    pub(crate) position: ProofPosition,
    pub(crate) stop: usize,
    pub(crate) attrs: Vec<ProofAttribute>,
    pub(crate) prefix_hash: String,
}

pub(crate) struct ProofAttribute {
    pub(crate) name: String,
    pub(crate) arguments: Vec<String>,
}

pub(crate) struct Termination {
    pub(crate) position: ProofPosition,
    pub(crate) induction: String,
    pub(crate) scope: Vec<String>,
}

pub(crate) struct ProofPosition {
    pub(crate) name: String,
    pub(crate) safe_name: String,
    pub(crate) start: usize,
    pub(crate) boundary: usize,
    pub(crate) tactic: Range<usize>,
    pub(crate) local: bool,
    pub(crate) tactic_text: String,
}

pub(crate) struct Step<T> {
    pub(crate) declaration: T,
    pub(crate) ir: ProofIr,
}

#[derive(Default)]
pub(crate) struct ProofAnalysis {
    pub(crate) proofs: Vec<Step<Proof>>,
    pub(crate) terminations: Vec<Step<Termination>>,
    pub(crate) errors: Vec<String>,
    pub(crate) termination_error: Option<String>,
}

impl ProofAnalysis {
    pub(crate) fn boundaries(
        analysis: &Analysis<'_>,
        source: &Path,
        cancel: &Cancellation,
    ) -> Result<Vec<Proof>> {
        let response = analysis.request(&[source], &["boundaries-strict"], Some(cancel))?;
        let mut lines = proof_records(&response, source)?;
        let mut proofs = Vec::new();
        for line in lines.by_ref().take_while(|line| *line != "end-file 1") {
            match split(line).as_slice() {
                [tag, fields @ ..] if tag == "boundary" => proofs.extend(Proof::parse(fields)?),
                [tag, message] if tag == "parse-error" => bail!("{message}"),
                _ => {}
            }
        }
        if lines.next() != Some("end") {
            bail!(
                "incomplete analyser response for {}: missing end",
                source.display()
            );
        }
        Ok(proofs)
    }

    pub(crate) fn scan(
        analysis: &Analysis<'_>,
        source: &Path,
        cancel: &Cancellation,
    ) -> Result<Self> {
        let response = crate::timing::detail("build.exec.node.analyse_boundaries", || {
            crate::timing::detail("build.exec.node.analyse_terminations", || {
                analysis.request(
                    &[source],
                    &[
                        "boundaries-recovering",
                        "terminations-strict",
                        "proof-ir-plans",
                    ],
                    Some(cancel),
                )
            })
        })?;
        let mut lines = proof_records(&response, source)?;
        let mut proofs = Vec::new();
        let mut terminations = Vec::new();
        let mut result = Self::default();
        for line in lines.by_ref().take_while(|line| *line != "end-file 1") {
            match split(line).as_slice() {
                [tag, fields @ ..] if tag == "boundary" => proofs.push(Proof::parse(fields)?),
                [tag, fields @ ..] if tag == "termination" => {
                    terminations.push(Termination::parse(fields)?);
                }
                [tag, message] if tag == "parse-error" => result.errors.push(message.clone()),
                [tag, message] if tag == "terminations-error" => {
                    result.termination_error = Some(message.clone());
                }
                [tag, id, _, _, _, steps, factories] if tag == "begin-proof-ir" => {
                    let ir = ProofIr {
                        steps: steps.clone(),
                        factories: factories.clone(),
                    };
                    if let Some(index) = id.strip_prefix('b') {
                        let declaration =
                            take_declaration(&mut proofs, index, result.proofs.len())?;
                        result.proofs.push(Step { declaration, ir });
                    } else if let Some(index) = id.strip_prefix('t') {
                        let declaration =
                            take_declaration(&mut terminations, index, result.terminations.len())?;
                        result.terminations.push(Step { declaration, ir });
                    } else {
                        bail!("bad proof-IR response id: {id}");
                    }
                }
                _ => {}
            }
        }
        if lines.next() != Some("end")
            || proofs.iter().any(Option::is_some)
            || terminations.iter().any(Option::is_some)
        {
            bail!(
                "incomplete analyser response for {}: missing proof-IR plans or end",
                source.display()
            );
        }
        Ok(result)
    }
}

fn proof_records<'a>(response: &'a str, source: &Path) -> Result<impl Iterator<Item = &'a str>> {
    let mut lines = response.lines().filter(|line| !line.is_empty());
    if lines
        .by_ref()
        .take(3)
        .ne(["version 1", "ok", "begin-file 1"])
    {
        bail!(
            "incomplete analyser response for {}: missing file envelope",
            source.display()
        );
    }
    Ok(lines)
}

fn take_declaration<T>(declarations: &mut [Option<T>], index: &str, expected: usize) -> Result<T> {
    if index.parse::<usize>()? == expected
        && let Some(declaration) = declarations.get_mut(expected).and_then(Option::take)
    {
        return Ok(declaration);
    }
    bail!("bad proof-IR response index: {index}, expected {expected}")
}

impl Proof {
    pub(crate) fn allows_failed_prefix(&self) -> bool {
        !self.position.local && self.attrs.is_empty()
    }

    fn parse(fields: &[String]) -> Result<Option<Self>> {
        let [
            kind,
            name,
            safe_name,
            start,
            stop,
            boundary,
            tactic_start,
            tactic_end,
            attrs,
            prefix_hash,
            local,
            tactic_text,
        ] = fields
        else {
            bail!("bad analyser boundary record");
        };
        Ok(Some(Self {
            position: ProofPosition::parse(
                name,
                safe_name,
                start,
                boundary,
                tactic_start.as_str()..tactic_end.as_str(),
                local,
                tactic_text,
            )?,
            kind: kind.clone(),
            stop: stop.parse()?,
            attrs: proof_attrs(attrs)?,
            prefix_hash: prefix_hash.clone(),
        }))
    }
}

impl Termination {
    fn parse(fields: &[String]) -> Result<Option<Self>> {
        let [
            name,
            safe_name,
            start,
            _,
            boundary,
            _,
            _,
            tactic_start,
            tactic_end,
            _,
            local,
            tactic_text,
            induction,
            scope,
        ] = fields
        else {
            bail!("bad analyser termination record");
        };
        Ok(Some(Self {
            position: ProofPosition::parse(
                name,
                safe_name,
                start,
                boundary,
                tactic_start.as_str()..tactic_end.as_str(),
                local,
                tactic_text,
            )?,
            induction: induction.clone(),
            scope: scope
                .split(',')
                .filter(|name| !name.is_empty())
                .map(str::to_owned)
                .collect(),
        }))
    }
}

impl ProofPosition {
    fn parse(
        name: &str,
        safe_name: &str,
        start: &str,
        boundary: &str,
        tactic: Range<&str>,
        local: &str,
        text: &str,
    ) -> Result<Self> {
        Ok(Self {
            name: name.to_owned(),
            safe_name: safe_name.to_owned(),
            start: start.parse()?,
            boundary: boundary.parse()?,
            tactic: tactic.start.parse()?..tactic.end.parse()?,
            local: local
                .parse()
                .map_err(|_| anyhow::anyhow!("bad analyser in_local: {local}"))?,
            tactic_text: text.to_owned(),
        })
    }
}

fn proof_attrs(encoded: &str) -> Result<Vec<ProofAttribute>> {
    let mut lines = encoded.split('\n');
    if lines.next() != Some("attrs") {
        bail!("bad proof attributes");
    }
    Ok(lines
        .map(|line| {
            let mut fields = line.split('\t').map(unescape);
            ProofAttribute {
                name: fields.next().unwrap_or_default(),
                arguments: fields.collect(),
            }
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use crate::analysis::split;

    use super::{Proof, ProofPosition, Termination, proof_attrs};

    #[test]
    fn attributes_round_trip_in_order_through_both_protocol_layers() {
        let value = "space tab\tnewline\nbackslash\\";
        let decoded = split(
            r"proof-attrs attrs\nflip\ta\tb\nflip\ncustom\t\tspace\\stab\\tnewline\\nbackslash\\\\",
        );
        let attrs = proof_attrs(&decoded[1]).unwrap();
        assert_eq!(attrs[0].name, "flip");
        assert_eq!(attrs[0].arguments, ["a", "b"]);
        assert_eq!(attrs[1].name, "flip");
        assert_eq!(attrs[1].arguments, [] as [String; 0]);
        assert_eq!(attrs[2].name, "custom");
        assert_eq!(attrs[2].arguments, ["", value]);
    }

    #[test]
    fn recovered_boundaries_preserve_empty_tactics_and_require_boolean_scope() {
        let text = "theorem marker marker 29 64 64 64 64 attrs prefix false ";
        let boundary = Proof::parse(&split(text)).unwrap().unwrap();
        assert_eq!(boundary.position.tactic_text, "");
        let bad = text.replace(" false ", " truex ");
        let error = Proof::parse(&split(&bad))
            .err()
            .expect("invalid theorem scope");
        assert_eq!(error.to_string(), "bad analyser in_local: truex");
        let bad_termination =
            r"marker marker 1 64 64 5 20 30 50 marker\sn\s=\sn truex simp\s[] marker_ind ";
        let error = Termination::parse(&split(bad_termination))
            .err()
            .expect("invalid termination scope");
        assert_eq!(error.to_string(), "bad analyser in_local: truex");
    }

    #[test]
    fn failed_prefix_selection_excludes_local_and_attributed_theorems() {
        let mut candidate = Proof {
            kind: "theorem".to_owned(),
            position: ProofPosition {
                name: "candidate".to_owned(),
                safe_name: "candidate".to_owned(),
                start: 0,
                boundary: 0,
                tactic: 0..0,
                local: false,
                tactic_text: String::new(),
            },
            stop: 0,
            attrs: Vec::new(),
            prefix_hash: String::new(),
        };
        assert!(candidate.allows_failed_prefix());
        candidate.attrs = proof_attrs("attrs\nexclude_simps\tattr_a_def").unwrap();
        assert!(!candidate.allows_failed_prefix());
        candidate.attrs.clear();
        candidate.position.local = true;
        assert!(!candidate.allows_failed_prefix());
    }
}

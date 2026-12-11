use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use anyhow::{Context, Result, anyhow, ensure};

pub(super) struct TheoryData {
    pub(super) parents: Vec<String>,
    pub(super) theorems: BTreeMap<String, Theorem>,
}

pub(super) struct Theorem {
    pub(super) oracles: BTreeSet<String>,
    pub(super) hypotheses: bool,
    pub(super) axiom: bool,
}

impl TheoryData {
    pub(super) fn read(path: &Path, theory: &str) -> Result<Self> {
        let text = fs::read_to_string(path)?;
        let value = Reader(&text)
            .item()
            .with_context(|| format!("malformed theory data: {}", path.display()))?;
        Self::decode(&value, theory)
            .with_context(|| format!("malformed theory data: {}", path.display()))
    }

    fn decode(value: &Expr<'_>, theory: &str) -> Result<Self> {
        let [Expr::Atom("theory"), header, core, _, _] = value.list()? else {
            return Err(malformed());
        };
        let (name, parents) = header.split_head()?;
        ensure!(name.string()? == theory, "incorrect theory name");
        let parents = parents
            .iter()
            .map(|entry| entry.split_head()?.0.string())
            .collect::<Result<_>>()?;
        let [tables, exports @ ..] = core.tagged("core-data")? else {
            return Err(malformed());
        };
        let [tables, ..] = tables.tagged("tables")? else {
            return Err(malformed());
        };
        let strings = tables
            .tagged("string-table")?
            .iter()
            .map(Expr::string)
            .collect::<Result<Vec<_>>>()?;
        let [Expr::Atom("exports"), _, _, theorems] = exports else {
            return Err(malformed());
        };
        let theorems = theorems
            .list()?
            .iter()
            .map(|entry| Theorem::decode(entry, &strings))
            .collect::<Result<_>>()?;
        Ok(Self { parents, theorems })
    }
}

impl Theorem {
    fn decode(entry: &Expr<'_>, strings: &[String]) -> Result<(String, Self)> {
        let [Expr::Atom(index), tag, info, terms] = entry.list()? else {
            return Err(malformed());
        };
        let (_, tags) = tag.split_head()?;
        let oracles = tags
            .iter()
            .map(Expr::string)
            .collect::<Result<BTreeSet<_>>>()?
            .into_iter()
            .filter(|name| name != "DISK_THM")
            .collect();
        let name = strings
            .get(index.parse::<usize>()?)
            .context("invalid string index in theory data")?
            .clone();
        let [Expr::Atom(class @ ("0" | "1" | "2")), Expr::Atom(_), ..] = info.list()? else {
            return Err(malformed());
        };
        let (_, hypotheses) = terms.split_head()?;
        Ok((
            name,
            Self {
                oracles,
                hypotheses: !hypotheses.is_empty(),
                axiom: *class == "0",
            },
        ))
    }
}

enum Expr<'a> {
    Atom(&'a str),
    Text(&'a str),
    List(Vec<Expr<'a>>),
}

impl Expr<'_> {
    fn list(&self) -> Result<&[Self]> {
        match self {
            Self::List(items) => Ok(items),
            Self::Atom("nil") => Ok(&[]),
            _ => Err(malformed()),
        }
    }

    fn split_head(&self) -> Result<(&Self, &[Self])> {
        self.list()?.split_first().context("missing list head")
    }

    fn tagged(&self, tag: &str) -> Result<&[Self]> {
        match self.split_head()? {
            (Self::Atom(name), rest) if *name == tag => Ok(rest),
            _ => Err(malformed()),
        }
    }

    fn string(&self) -> Result<String> {
        let Self::Text(raw) = self else {
            return Err(malformed());
        };
        crate::source_directives::decode_string(raw)
    }
}

struct Reader<'a>(&'a str);

impl<'a> Reader<'a> {
    fn item(&mut self) -> Result<Expr<'a>> {
        self.0 = self.0.trim_start();
        match self.0.as_bytes().first() {
            Some(b'(') => self.list(),
            Some(b'"') => self.quoted('"').map(Expr::Text),
            Some(b'|') => self.quoted('|').map(Expr::Atom),
            None | Some(b')') => Err(malformed()),
            _ => {
                let end = self
                    .0
                    .find(|ch: char| ch.is_ascii_whitespace() || ch == '(' || ch == ')')
                    .unwrap_or(self.0.len());
                let (atom, rest) = self.0.split_at(end);
                self.0 = rest;
                Ok(Expr::Atom(atom))
            }
        }
    }

    fn quoted(&mut self, quote: char) -> Result<&'a str> {
        let text = &self.0[1..];
        let mut escape = false;
        for (index, ch) in text.char_indices() {
            if ch == quote && !escape {
                self.0 = &text[index + 1..];
                return Ok(&text[..index]);
            }
            escape = ch == '\\' && !escape;
        }
        Err(malformed())
    }

    fn list(&mut self) -> Result<Expr<'a>> {
        self.0 = &self.0[1..];
        let mut items = Vec::new();
        loop {
            self.0 = self.0.trim_start();
            if let Some(tail) = self.0.strip_prefix(')') {
                self.0 = tail;
                return Ok(Expr::List(items));
            }
            let item = self.item()?;
            if let Expr::Atom(".") = item {
                match self.item()? {
                    Expr::List(tail) => items.extend(tail),
                    Expr::Atom("nil") => (),
                    tail => items.push(tail),
                }
                self.0 = self
                    .0
                    .trim_start()
                    .strip_prefix(')')
                    .context("unterminated dotted pair")?;
                return Ok(Expr::List(items));
            }
            items.push(item);
        }
    }
}

fn malformed() -> anyhow::Error {
    anyhow!("invalid theory export")
}

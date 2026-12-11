use std::io;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Numbering<'a> {
    theorems: Vec<TheoremIndex<'a>>,
    tagged: Vec<TaggedIndex<'a>>,
}

#[derive(Debug, PartialEq, Eq)]
struct TheoremIndex<'a> {
    name: &'a str,
    theory: &'a str,
    index: &'a str,
}

#[derive(Debug, PartialEq, Eq)]
struct TaggedIndex<'a> {
    theory: Sexp<'a>,
    index: &'a str,
    saved: Sexp<'a>,
    anonymous: &'a str,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Sexp<'a> {
    Atom(&'a str),
    List(Vec<Sexp<'a>>, Option<Box<Sexp<'a>>>),
}

impl<'a> Sexp<'a> {
    fn atom(&self) -> Option<&'a str> {
        match self {
            Self::Atom(atom) => Some(atom),
            Self::List(..) => None,
        }
    }

    fn items(&self) -> Option<&[Self]> {
        match self {
            Self::Atom("nil") => Some(&[]),
            Self::List(items, tail)
                if tail.as_ref().is_none_or(|tail| tail.atom() == Some("nil")) =>
            {
                Some(items)
            }
            _ => None,
        }
    }

    fn tagged(&self, name: &str) -> Option<&[Self]> {
        let (tag, fields) = self.items()?.split_first()?;
        (tag.atom() == Some(name)).then_some(fields)
    }

    fn tagged_indexes(&self, result: &mut Vec<TaggedIndex<'a>>) -> Option<()> {
        let Self::List(fields, tail) = self else {
            return Some(());
        };
        if let [
            Self::Atom("tag-th"),
            Self::List(tag, _),
            _,
            saved,
            anonymous,
            ..,
        ] = fields.as_slice()
            && let [theory, index, ..] = tag.as_slice()
        {
            result.push(TaggedIndex {
                theory: theory.clone(),
                index: index.atom()?,
                saved: saved.clone(),
                anonymous: anonymous.atom()?,
            });
            return Some(());
        }
        for item in fields {
            item.tagged_indexes(result)?;
        }
        if let Some(tail) = tail {
            tail.tagged_indexes(result)?;
        }
        Some(())
    }
}

struct Parser<'a> {
    text: &'a str,
    offset: usize,
}

impl<'a> Parser<'a> {
    fn parse(&mut self, depth: u16) -> Option<Sexp<'a>> {
        self.whitespace();
        match self.byte()? {
            b'(' if depth < 1024 => self.list(depth + 1),
            b'(' | b')' => None,
            b'"' | b'|' => self.quoted().map(Sexp::Atom),
            _ => self.atom().map(Sexp::Atom),
        }
    }

    fn list(&mut self, depth: u16) -> Option<Sexp<'a>> {
        self.offset += 1;
        let mut items = Vec::new();
        loop {
            self.whitespace();
            match self.byte()? {
                b')' => {
                    self.offset += 1;
                    return Some(Sexp::List(items, None));
                }
                b'.' if self
                    .text
                    .as_bytes()
                    .get(self.offset + 1)
                    .is_some_and(u8::is_ascii_whitespace) =>
                {
                    self.offset += 1;
                    let tail = self.parse(depth)?;
                    self.whitespace();
                    if self.byte()? != b')' {
                        return None;
                    }
                    self.offset += 1;
                    return Some(match tail {
                        Sexp::List(mut more, tail) => {
                            items.append(&mut more);
                            Sexp::List(items, tail)
                        }
                        Sexp::Atom("nil") => Sexp::List(items, None),
                        value @ Sexp::Atom(_) => Sexp::List(items, Some(Box::new(value))),
                    });
                }
                _ => items.push(self.parse(depth)?),
            }
        }
    }

    fn atom(&mut self) -> Option<&'a str> {
        let start = self.offset;
        while self
            .byte()
            .is_some_and(|byte| !byte.is_ascii_whitespace() && byte != b'(' && byte != b')')
        {
            self.offset += 1;
        }
        self.text.get(start..self.offset)
    }

    fn quoted(&mut self) -> Option<&'a str> {
        let quote = self.byte()?;
        let start = self.offset;
        self.offset += 1;
        loop {
            let byte = self.byte()?;
            self.offset += 1;
            if byte == quote {
                return self.text.get(start..self.offset);
            }
            if byte == b'\\' {
                self.offset += 1;
            }
        }
    }

    fn whitespace(&mut self) {
        while self.byte().is_some_and(|byte| byte.is_ascii_whitespace()) {
            self.offset += 1;
        }
    }

    fn byte(&self) -> Option<u8> {
        self.text.as_bytes().get(self.offset).copied()
    }
}

impl<'a> Numbering<'a> {
    pub(crate) fn read(text: &'a str) -> io::Result<Self> {
        Self::parse(text)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "theory data unreadable"))
    }

    fn parse(text: &'a str) -> Option<Self> {
        let mut parser = Parser { text, offset: 0 };
        let data = parser.parse(0)?;
        let [_, core, _, loadable] = data.tagged("theory")? else {
            return None;
        };
        let [
            Sexp::Atom("core-data"),
            tables,
            Sexp::Atom("exports"),
            _,
            _,
            theorems,
        ] = core.items()?
        else {
            return None;
        };
        let strings = tables.tagged("tables")?.first()?.tagged("string-table")?;
        let string = |index: &Sexp<'a>| strings.get(index.atom()?.parse::<usize>().ok()?)?.atom();
        let theorems: Option<Vec<_>> = theorems
            .items()?
            .iter()
            .map(|theorem| {
                let [name, tag, ..] = theorem.items()? else {
                    return None;
                };
                let (identity, _) = tag.items()?.split_first()?;
                let [numbering, ..] = identity.items()? else {
                    return None;
                };
                let [theory, index, ..] = numbering.items()? else {
                    return None;
                };
                Some(TheoremIndex {
                    name: string(name)?,
                    theory: string(theory)?,
                    index: index.atom()?,
                })
            })
            .collect();
        let mut tagged = Vec::new();
        loadable.tagged_indexes(&mut tagged)?;
        Some(Self {
            theorems: theorems?,
            tagged,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::Numbering;

    const DATA: &str = r#"
        (theory ("A")
         (core-data (tables (string-table "A" "test"))
          exports (nil) (nil) ((1 (((0 5) (0 3)) "DISK_THM") info terms)))
         (incorporate)
         (loadable-thydata ("test" (tag-th (0 4 2 "DISK_THM") terms t 17))))
    "#;

    #[test]
    fn compares_local_theorem_and_thydata_indexes() {
        let baseline = Numbering::read(DATA).unwrap();
        let other_proof = DATA.replace("(0 3)", "(0 9)");
        assert_eq!(baseline, Numbering::read(&other_proof).unwrap());
        for changed in [
            DATA.replace("(0 5)", "(0 6)"),
            DATA.replace("(0 4 2", "(0 5 2"),
            DATA.replace("terms t 17", "terms u 17"),
            DATA.replace("terms t 17", "terms t 18"),
        ] {
            assert_ne!(baseline, Numbering::read(&changed).unwrap());
        }
        assert!(Numbering::read(&DATA.replace("string-table", "invalid-table")).is_err());
    }
}

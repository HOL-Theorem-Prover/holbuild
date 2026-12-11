pub(crate) fn extra_deps(source: &str) -> Vec<String> {
    path_directives(source, "holbuild_extra_deps")
}

pub(crate) fn extra_outputs(source: &str) -> Vec<String> {
    path_directives(source, "holbuild_extra_outputs")
}

fn path_directives(source: &str, directive: &str) -> Vec<String> {
    let mut tokens = Lexer(source).peekable();
    let mut paths = Vec::new();
    while let Some(token) = tokens.next() {
        if token != Token::Word(directive) || tokens.peek() != Some(&Token::Open) {
            continue;
        }
        tokens.next();
        let mut declared = Vec::new();
        loop {
            match tokens.next() {
                Some(Token::String(path)) => declared.push(path),
                Some(Token::Comma) => (),
                Some(Token::Close) => {
                    paths.extend(declared);
                    break;
                }
                _ => break,
            }
        }
    }
    paths
}

#[derive(PartialEq, Eq)]
enum Token<'a> {
    Word(&'a str),
    String(String),
    Open,
    Close,
    Comma,
    Other,
}

struct Lexer<'a>(&'a str);

impl Lexer<'_> {
    fn skip_comments(&mut self) {
        while let Some(comment) = self.0.trim_start().strip_prefix("(*") {
            self.0 = comment;
            let mut depth = 1;
            while depth > 0 {
                let Some(at) = self.0.find(['(', '*']) else {
                    self.0 = "";
                    return;
                };
                let rest = &self.0[at..];
                if let Some(tail) = rest.strip_prefix("(*") {
                    depth += 1;
                    self.0 = tail;
                } else if let Some(tail) = rest.strip_prefix("*)") {
                    depth -= 1;
                    self.0 = tail;
                } else {
                    self.0 = &rest[1..];
                }
            }
        }
    }

    fn string(&mut self) -> Option<String> {
        let mut path = String::new();
        while let Some(head) = self.0.chars().next() {
            self.0 = &self.0[head.len_utf8()..];
            match head {
                '"' => return Some(path),
                '\\' => {
                    let escaped = self.0.chars().next()?;
                    self.0 = &self.0[escaped.len_utf8()..];
                    path.push(match escaped {
                        't' => '\t',
                        'n' => '\n',
                        'r' => '\r',
                        other => other,
                    });
                }
                _ => path.push(head),
            }
        }
        None
    }
}

impl<'a> Iterator for Lexer<'a> {
    type Item = Token<'a>;

    fn next(&mut self) -> Option<Self::Item> {
        self.skip_comments();
        let rest = self.0.trim_start();
        let head = rest.chars().next()?;
        self.0 = &rest[head.len_utf8()..];
        Some(match head {
            '[' => Token::Open,
            ']' => Token::Close,
            ',' => Token::Comma,
            '"' => self.string().map_or(Token::Other, Token::String),
            head if head.is_ascii_alphabetic() || head == '_' => {
                let end = rest
                    .find(|ch: char| !ch.is_ascii_alphanumeric() && !matches!(ch, '_' | '\''))
                    .unwrap_or(rest.len());
                self.0 = &rest[end..];
                Token::Word(&rest[..end])
            }
            _ => Token::Other,
        })
    }
}

pub(crate) fn decode_string(raw: &str) -> anyhow::Result<String> {
    let mut decoded = Vec::new();
    let mut chars = raw.bytes();
    while let Some(ch) = chars.next() {
        let ch = if ch == b'\\' {
            let code = chars
                .next()
                .ok_or_else(|| anyhow::anyhow!("incomplete SML string escape"))?;
            match code {
                b'n' => b'\n',
                b't' => b'\t',
                b'r' => b'\r',
                b'a' => 7,
                b'b' => 8,
                b'v' => 11,
                b'f' => 12,
                b'0'..=b'9' => {
                    let escape = [
                        code,
                        chars.next().unwrap_or_default(),
                        chars.next().unwrap_or_default(),
                    ];
                    std::str::from_utf8(&escape)?.parse::<u8>()?
                }
                code => code,
            }
        } else {
            ch
        };
        decoded.push(ch);
    }
    Ok(String::from_utf8(decoded)?)
}

pub(crate) fn code_occurrences<'a>(source: &str, names: &'a [&str]) -> Vec<(usize, &'a str)> {
    let mut lexer = Lexer(source);
    let mut matches = Vec::new();
    let mut remaining = source;
    let mut line = 1;
    loop {
        lexer.skip_comments();
        let rest = lexer.0.trim_start();
        let skipped = remaining.len() - rest.len();
        line += memchr::memchr_iter(b'\n', &remaining.as_bytes()[..skipped]).count();
        let preceding = (source.len() - rest.len())
            .checked_sub(1)
            .map(|index| source.as_bytes()[index]);
        if !preceding.is_some_and(word_byte) {
            for &name in names {
                if rest.strip_prefix(name).is_some_and(|tail| {
                    !tail.as_bytes().first().is_some_and(|byte| word_byte(*byte))
                }) {
                    matches.push((line, name));
                }
            }
        }
        remaining = rest;
        if lexer.next().is_none() {
            break;
        }
    }
    matches
}

fn word_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\'')
}

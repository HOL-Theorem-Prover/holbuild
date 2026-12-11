use std::fmt::Write as _;
use std::path::Path;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Quotation {
    Delimited(&'static [u8]),
    Statement,
    Terms,
    Verbatim,
}

#[derive(Default)]
struct Code {
    stack: Vec<Opener>,
    pending: Option<Quotation>,
}

enum Mode {
    Code(Code),
    Quote(Quotation),
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Opener {
    symbol: u8,
    offset: usize,
}

struct Scan<'a> {
    text: &'a [u8],
    index: usize,
    modes: Vec<Mode>,
}

impl Scan<'_> {
    fn unclosed(&mut self, stop: usize, filter: impl Fn(u8) -> bool) -> Option<Opener> {
        let mut candidate = None;
        loop {
            let mode = self.modes.pop()?;
            if self.index >= stop && candidate.is_none() {
                let Mode::Code(code) = &mode else { return None };
                let opener = code.stack.last().copied()?;
                if self.index != stop || !filter(opener.symbol) {
                    return None;
                }
                candidate = Some(opener);
            }
            if self.index >= self.text.len() {
                return candidate;
            }
            let control = match mode {
                Mode::Code(code) => self.code(code, candidate),
                Mode::Quote(quote) => self.quote(quote),
            };
            match control {
                Control::Next => (),
                Control::Boundary => return candidate,
                Control::Closed => return None,
            }
        }
    }

    fn code(&mut self, mut code: Code, candidate: Option<Opener>) -> Control {
        let tail = &self.text[self.index..];
        let current = tail[0];
        let mode = match tail {
            [b'(', b'*', ..] => {
                self.index = comment_end(self.text, self.index + 2);
                None
            }
            [b'"', ..] | [b'#', b'"', ..] => {
                let start = self.index + if current == b'#' { 2 } else { 1 };
                self.index = literal_end(self.text, start, b"\"", false);
                None
            }
            [b'`', b'`', ..] => Some(self.enter(b"``", b"``")),
            [b'`', ..] => Some(self.enter(b"`", b"`")),
            _ if tail.starts_with("‘".as_bytes()) => {
                Some(self.enter("‘".as_bytes(), "’".as_bytes()))
            }
            _ if tail.starts_with("“".as_bytes()) => {
                Some(self.enter("“".as_bytes(), "”".as_bytes()))
            }
            [b'(' | b'[' | b'{', ..] => {
                code.stack.push(Opener {
                    symbol: current,
                    offset: self.index,
                });
                self.index += 1;
                None
            }
            [b')' | b']' | b'}', ..] => {
                self.index += 1;
                if let Some(opener) = code
                    .stack
                    .last()
                    .filter(|opener| closes(opener.symbol, current))
                {
                    if Some(*opener) == candidate {
                        return Control::Closed;
                    }
                    code.stack.pop();
                    if code.stack.is_empty() && matches!(self.modes.last(), Some(Mode::Quote(_))) {
                        return Control::Next;
                    }
                }
                None
            }
            _ if current.is_ascii_alphabetic() || current == b'\'' => {
                return self.word(code, candidate.is_some());
            }
            _ if symbolic(current) => self.operator(&mut code),
            _ => {
                self.index += 1;
                None
            }
        };
        self.modes.push(Mode::Code(code));
        self.modes.extend(mode.map(Mode::Quote));
        Control::Next
    }

    fn word(&mut self, mut code: Code, has_opener: bool) -> Control {
        let end = skip(self.text, self.index + 1, identifier);
        let name = &self.text[self.index..end];
        let hol_keyword = starts_line(self.text, self.index)
            && self.text.get(end) != Some(&b'.')
            && (boundary(name) || matches!(name, b"Ancestors" | b"Libs"))
            && (name != b"Datatype"
                || self
                    .text
                    .get(skip(self.text, end, |byte| matches!(byte, b' ' | b'\t')))
                    == Some(&b':'));
        self.index = end;
        if hol_keyword {
            if has_opener {
                return Control::Boundary;
            }
            code = Code {
                stack: Vec::new(),
                pending: body(name),
            };
            self.modes.clear();
        }
        self.modes.push(Mode::Code(code));
        Control::Next
    }

    fn operator(&mut self, code: &mut Code) -> Option<Quotation> {
        let start = self.index;
        self.index = skip(self.text, start + 1, symbolic);
        if self.index == start + 1 && code.stack.is_empty() {
            match self.text[start] {
                b':' => return code.pending.take(),
                b'=' if code.pending == Some(Quotation::Statement) => code.pending = None,
                _ => (),
            }
        }
        None
    }

    fn enter(&mut self, opening: &[u8], closing: &'static [u8]) -> Quotation {
        self.index += opening.len();
        Quotation::Delimited(closing)
    }

    fn quote(&mut self, quote: Quotation) -> Control {
        let tail = &self.text[self.index..];
        if let Quotation::Delimited(close) = quote
            && tail.starts_with(close)
            && (close != b"`" || !tail.starts_with(b"``"))
        {
            self.index += close.len();
            return Control::Next;
        }
        let current = tail[0];
        match tail {
            [b'(', b'*', ..] => self.index = comment_end(self.text, self.index + 2),
            [b'`', b'`', ..] => self.index += 2,
            [b'"', ..] => self.index = literal_end(self.text, self.index + 1, b"\"", true),
            _ if tail.starts_with("‹".as_bytes()) => {
                self.index = literal_end(self.text, self.index + 3, "›".as_bytes(), true);
            }
            _ if tail.starts_with("«".as_bytes()) => {
                self.index = literal_end(self.text, self.index + 2, "»".as_bytes(), true);
            }
            [b'^', b'^', ..] => self.index = skip(self.text, self.index + 2, |byte| byte == b'^'),
            [b'^', b'(', ..] => {
                self.modes.push(Mode::Quote(quote));
                self.modes.push(Mode::Code(Code {
                    stack: vec![Opener {
                        symbol: b'(',
                        offset: self.index + 1,
                    }],
                    pending: None,
                }));
                self.index += 2;
                return Control::Next;
            }
            _ if starts_line(self.text, self.index) && current.is_ascii_alphabetic() => {
                let end = skip(self.text, self.index + 1, identifier);
                if ends_quote(quote, &self.text[self.index..end]) {
                    return Control::Next;
                }
                self.index = end;
            }
            _ => self.index += 1,
        }
        self.modes.push(Mode::Quote(quote));
        Control::Next
    }
}

enum Control {
    Next,
    Boundary,
    Closed,
}

fn body(word: &[u8]) -> Option<Quotation> {
    match word {
        b"Theorem" | b"Triviality" => Some(Quotation::Statement),
        b"Definition" | b"Datatype" | b"Inductive" | b"CoInductive" => Some(Quotation::Terms),
        b"Quote" => Some(Quotation::Verbatim),
        _ => None,
    }
}

fn boundary(word: &[u8]) -> bool {
    body(word).is_some()
        || matches!(
            word,
            b"Theory"
                | b"Resume"
                | b"Finalise"
                | b"Type"
                | b"Overload"
                | b"Proof"
                | b"QED"
                | b"Termination"
                | b"End"
        )
}

fn ends_quote(quote: Quotation, word: &[u8]) -> bool {
    match quote {
        Quotation::Delimited(_) => false,
        Quotation::Verbatim => word == b"End",
        Quotation::Statement | Quotation::Terms => {
            boundary(word)
                || matches!(
                    word,
                    b"val"
                        | b"fun"
                        | b"structure"
                        | b"signature"
                        | b"datatype"
                        | b"type"
                        | b"local"
                        | b"open"
                        | b"include"
                        | b"exception"
                        | b"infix"
                        | b"infixr"
                        | b"nonfix"
                        | b"abstype"
                        | b"eqtype"
                        | b"functor"
                )
        }
    }
}

fn closes(open: u8, close: u8) -> bool {
    matches!((open, close), (b'(', b')') | (b'[', b']') | (b'{', b'}'))
}

fn starts_line(text: &[u8], index: usize) -> bool {
    text.get(index.wrapping_sub(1))
        .is_none_or(|&byte| byte == b'\n')
}

fn symbolic(byte: u8) -> bool {
    b"!%&$#+-/:<=>?@\\~^|*".contains(&byte)
}

fn identifier(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\'')
}

fn whitespace(byte: u8) -> bool {
    byte.is_ascii_whitespace() || byte == 11
}

fn skip(text: &[u8], mut index: usize, predicate: impl Fn(u8) -> bool) -> usize {
    while text.get(index).is_some_and(|&byte| predicate(byte)) {
        index += 1;
    }
    index
}

pub(crate) fn comment_end(text: &[u8], mut index: usize) -> usize {
    let mut depth = 1;
    while index < text.len() {
        match text[index..] {
            [b'(', b'*', ..] => {
                depth += 1;
                index += 2;
            }
            [b'*', b')', ..] => {
                depth -= 1;
                index += 2;
                if depth == 0 {
                    return index;
                }
            }
            _ => index += 1,
        }
    }
    text.len()
}

fn literal_end(text: &[u8], mut index: usize, close: &[u8], multiline: bool) -> usize {
    while index < text.len() {
        let tail = &text[index..];
        if !multiline && tail[0] == b'\n' {
            break;
        }
        if tail.starts_with(close) {
            return index + close.len();
        }
        match tail {
            [b'\\', next, ..] if whitespace(*next) => {
                index = skip(text, index + 1, whitespace);
                if text.get(index) == Some(&b'\\') {
                    index += 1;
                }
            }
            [b'\\', b'^', ..] if !multiline => index += 3,
            [b'\\', ..] => index += 2,
            _ => index += 1,
        }
    }
    index.min(text.len())
}

fn unclosed(source: &str, stop: usize, accepts: impl Fn(u8) -> bool) -> Option<Opener> {
    let mut scan = Scan {
        text: source.as_bytes(),
        index: 0,
        modes: vec![Mode::Code(Code::default())],
    };
    scan.unclosed(stop, accepts)
}

pub(crate) struct Position<'a> {
    pub(crate) path: &'a str,
    pub(crate) line: usize,
    pub(crate) column: usize,
}

impl<'a> Position<'a> {
    pub(crate) fn parse(text: &'a str) -> Option<Self> {
        let (prefix, last) = text.rsplit_once(':')?;
        let (prefix, previous) = prefix.rsplit_once(':')?;
        let (path, line, column) = if let Some((column, _)) = range(previous) {
            let (path, line) = prefix.rsplit_once(':')?;
            decimal(last)?;
            (path, line, column)
        } else {
            let column = range(last).map_or(last, |(column, _)| column);
            (prefix, previous, column)
        };
        Some(Self {
            path,
            line: decimal(line)?,
            column: decimal(column)?,
        })
    }
}

fn decimal(text: &str) -> Option<usize> {
    if text.bytes().all(|byte| byte.is_ascii_digit()) {
        text.parse().ok()
    } else {
        None
    }
}

fn range(text: &str) -> Option<(&str, usize)> {
    let (start, end) = text.split_once('-')?;
    Some((start, decimal(end)?))
}

pub(crate) fn append_note(
    out: &mut String,
    path: &Path,
    source: &str,
    message: &str,
    position: &Position<'_>,
) {
    let Some(opener) = opener_at(source, message, position) else {
        return;
    };
    let prefix = &source[..opener.offset];
    let opened_line = prefix.bytes().filter(|byte| *byte == b'\n').count() + 1;
    let opened_col = prefix
        .rsplit_once('\n')
        .map_or(prefix, |(_, tail)| tail)
        .len()
        + 1;
    let excerpt = source.split('\n').nth(opened_line - 1).unwrap_or_default();
    if !out.ends_with('\n') {
        out.push('\n');
    }
    writeln!(
        out,
        "note: unclosed '{}' opened at {}:{opened_line}:{opened_col}\n  | {excerpt}",
        char::from(opener.symbol),
        path.display()
    )
    .ok();
}

fn opener_at(source: &str, message: &str, position: &Position<'_>) -> Option<Opener> {
    let lines = position.line.checked_sub(1)?;
    let column = position.column.checked_sub(1)?;
    let mut text = source.split_inclusive('\n');
    let offset = text.by_ref().take(lines).map(str::len).sum::<usize>();
    let line = text
        .next()
        .or_else(|| (offset == source.len()).then_some(""))?;
    if column > line.trim_end_matches('\n').len() {
        return None;
    }
    let at = offset + column;
    match message {
        "expected closing parenthesis" => unclosed(source, at, |symbol| symbol == b'('),
        "expected close delimiter" | "expected 'QED'" | "expected 'End'" => {
            unclosed(source, at, |_| true)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{Opener, unclosed};

    #[test]
    fn keyword_at_column_zero_inside_quote_does_not_hide_outer_opener() {
        let header = "Theorem broken:\n  T\nProof\n";
        let proof = "  (ALL_TAC >> Q.SUBGOAL_THEN `(\nval )` ASSUME_TAC\n";
        assert!(
            unclosed(
                &format!("{header}{proof}QED\n"),
                header.len() + proof.len(),
                |_| true
            ) == Some(Opener {
                symbol: b'(',
                offset: header.len() + 2
            })
        );
    }

    #[test]
    fn hol_header_boundary_prevents_later_closer_hiding_the_opener() {
        let header = "Theory A[bare\n";
        for entry in ["Ancestors list", "Libs bossLib"] {
            assert!(
                unclosed(
                    &format!("{header}{entry}\nval next = [1];\n]\n"),
                    header.len(),
                    |_| true
                ) == Some(Opener {
                    symbol: b'[',
                    offset: "Theory A".len()
                })
            );
        }
    }

    #[test]
    fn sml_control_escape_does_not_hide_an_opener_after_the_string() {
        let prefix = "Proof\n  (fn _ => ALL_TAC) \"\\^\\\" >> ";
        let tactic = "(ALL_TAC\n";
        assert!(
            unclosed(
                &format!("{prefix}{tactic}QED\n"),
                prefix.len() + tactic.len(),
                |_| true
            ) == Some(Opener {
                symbol: b'(',
                offset: prefix.len()
            })
        );
    }
}

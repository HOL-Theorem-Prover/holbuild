use std::iter::Peekable;
use std::slice::Iter;

use anyhow::{Result, bail};

pub(super) fn inline_inputs(text: &[u8]) -> Result<Vec<String>> {
    let mut tokens = Lexer {
        bytes: text.iter().peekable(),
    };
    let mut keyword = None;
    let mut inputs = Vec::new();
    while let Some(token) = tokens.token() {
        let declaration = match &token {
            Token::Word(word) if word.as_slice() == b"holbuild_extra_deps" => {
                Some(("holbuild_extra_deps", true))
            }
            Token::Word(word) if word.as_slice() == b"holbuild_extra_outputs" => {
                Some(("holbuild_extra_outputs", false))
            }
            _ => None,
        };
        if let Some((name, input)) = keyword.take()
            && matches!(token, Token::Open)
        {
            for string in tokens.string_list(name)? {
                if input {
                    inputs.push(string);
                }
            }
        }
        keyword = declaration;
    }
    Ok(inputs)
}

enum Token {
    Word(Vec<u8>),
    Quoted(String),
    Open,
    Close,
    Comma,
    Other,
}

struct Lexer<'a> {
    bytes: Peekable<Iter<'a, u8>>,
}

impl Lexer<'_> {
    fn token(&mut self) -> Option<Token> {
        while let Some(&byte) = self.bytes.next() {
            if byte.is_ascii_whitespace() {
                continue;
            }
            if byte == b'(' && self.bytes.next_if_eq(&&b'*').is_some() {
                self.comment();
                continue;
            }
            return Some(match byte {
                b'"' => Token::Quoted(self.quoted()),
                b'[' => Token::Open,
                b']' => Token::Close,
                b',' => Token::Comma,
                b'a'..=b'z' | b'A'..=b'Z' | b'_' => Token::Word(self.word(byte)),
                _ => Token::Other,
            });
        }
        None
    }

    fn word(&mut self, first: u8) -> Vec<u8> {
        let mut word = vec![first];
        while let Some(&byte) = self
            .bytes
            .next_if(|&&byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\''))
        {
            word.push(byte);
        }
        word
    }

    fn comment(&mut self) {
        let mut depth = 1;
        while let Some(&byte) = self.bytes.next() {
            match byte {
                b'(' if self.bytes.next_if_eq(&&b'*').is_some() => depth += 1,
                b'*' if self.bytes.next_if_eq(&&b')').is_some() => {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                _ => (),
            }
        }
    }

    fn quoted(&mut self) -> String {
        let mut text = Vec::new();
        while let Some(&byte) = self.bytes.next() {
            match byte {
                b'"' => break,
                b'\\' => {
                    if let Some(&escaped) = self.bytes.next() {
                        if escaped.is_ascii_whitespace() {
                            let _ = self.bytes.by_ref().find(|&&byte| byte == b'\\');
                        } else {
                            text.push(escaped);
                        }
                    }
                }
                _ => text.push(byte),
            }
        }
        String::from_utf8_lossy(&text).into_owned()
    }

    fn string_list(&mut self, keyword: &str) -> Result<Vec<String>> {
        let mut strings = Vec::new();
        loop {
            match self.token() {
                Some(Token::Quoted(text)) => strings.push(text),
                Some(Token::Comma) => (),
                Some(Token::Close) => return Ok(strings),
                _ => bail!("expected literal string list after {keyword}"),
            }
        }
    }
}

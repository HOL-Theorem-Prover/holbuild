use std::fs;
use std::io;
use std::path::Path;
use std::time::Duration;

use crate::HttpTimeout;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use ureq::http::HeaderMap;
use ureq::http::header::{AUTHORIZATION, HeaderName, HeaderValue};

/// The supported request options in a curl configuration file.
#[derive(Clone, Default)]
pub struct CurlConfig {
    user: Option<HeaderValue>,
    connect: Option<Duration>,
    headers: HeaderMap,
}

impl CurlConfig {
    /// # Errors
    /// The file must be readable and use supported curl options.
    pub fn read(path: &Path) -> io::Result<Self> {
        let text = fs::read_to_string(path).map_err(|error| {
            io::Error::new(
                error.kind(),
                format!("could not read curl config {}: {error}", path.display()),
            )
        })?;
        text.parse()
            .map_err(|error| invalid(format!("curl config {}: {error}", path.display())))
    }

    #[must_use]
    pub fn timeouts(&self, desired: HttpTimeout) -> HttpTimeout {
        HttpTimeout {
            connect: self.connect.or(desired.connect),
            ..desired
        }
    }

    /// Adds configured headers. URL credentials override the `user` option.
    ///
    /// # Errors
    /// Invalid URL credentials are rejected.
    pub fn apply(&self, headers: &mut HeaderMap, url_user: Option<&str>) -> io::Result<()> {
        for (name, value) in &self.headers {
            headers.append(name, value.clone());
        }
        if !headers.contains_key(AUTHORIZATION) {
            let url_user = url_user.map(basic_authorization).transpose()?;
            if let Some(user) = url_user.or_else(|| self.user.clone()) {
                headers.insert(AUTHORIZATION, user);
            }
        }
        Ok(())
    }
}

impl std::str::FromStr for CurlConfig {
    type Err = io::Error;

    fn from_str(text: &str) -> io::Result<Self> {
        let mut config = Self::default();
        for line in text.lines().map(str::trim_start) {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let (name, remaining) = line.split_at(line.find(separator).unwrap_or(line.len()));
            let option = name.strip_prefix("--").unwrap_or(name);
            let remaining = remaining.trim_start();
            if name.starts_with("--") && remaining.starts_with(['=', ':']) {
                return Err(invalid(format!(
                    "unsupported separator after {name} (curl reads it as part of the value)"
                )));
            }
            let value = || parse_value(remaining.trim_start_matches(separator));
            match option {
                "user" => config.user = Some(basic_authorization(&value()?)?),
                "header" => {
                    let (name, value) = parse_header(&value()?)?;
                    config.headers.append(name, value);
                }
                "connect-timeout" => {
                    config.connect = Some(
                        value()?
                            .parse::<f64>()
                            .ok()
                            .and_then(|seconds| Duration::try_from_secs_f64(seconds).ok())
                            .ok_or_else(|| invalid("invalid connect-timeout option"))?,
                    );
                }
                _ => return Err(invalid(format!("unsupported option {option}"))),
            }
        }
        Ok(config)
    }
}

fn basic_authorization(user: &str) -> io::Result<HeaderValue> {
    let user = if user.contains(':') {
        user.to_owned()
    } else {
        format!("{user}:")
    };
    let mut value = HeaderValue::from_str(&format!("Basic {}", STANDARD.encode(user)))
        .map_err(|_| invalid("invalid user option"))?;
    value.set_sensitive(true);
    Ok(value)
}

fn parse_header(text: &str) -> io::Result<(HeaderName, HeaderValue)> {
    let (name, value) = text
        .split_once(':')
        .ok_or_else(|| invalid("invalid header option"))?;
    let name = HeaderName::from_bytes(name.trim().as_bytes())
        .map_err(|_| invalid("invalid header name"))?;
    let mut value =
        HeaderValue::from_str(value.trim()).map_err(|_| invalid("invalid header value"))?;
    value.set_sensitive(true);
    Ok((name, value))
}

fn separator(character: char) -> bool {
    character.is_ascii_whitespace() || matches!(character, '=' | ':')
}

fn parse_value(text: &str) -> io::Result<String> {
    let Some(quoted) = text.strip_prefix('"') else {
        return Ok(text
            .split_ascii_whitespace()
            .next()
            .unwrap_or("")
            .to_owned());
    };
    let mut value = String::new();
    let mut chars = quoted.chars();
    while let Some(character) = chars.next() {
        match character {
            '"' => return Ok(value),
            '\\' => value.push(match chars.next() {
                Some('t') => '\t',
                Some('n') => '\n',
                Some('r') => '\r',
                Some('v') => '\u{b}',
                Some(other) => other,
                None => break,
            }),
            other => value.push(other),
        }
    }
    Err(invalid("unterminated quoted value"))
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

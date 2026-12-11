use std::env;
use std::fs;

use anyhow::{Context, Result, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use holbuild_core::http_types::header::{AUTHORIZATION, HeaderName, HeaderValue};
use holbuild_core::http_types::{HeaderMap, Request, Response};
use holbuild_core::{HttpBody, HttpClient, HttpSendBody, HttpTimeout};
use url::Url;

pub(super) struct Endpoint {
    url: Url,
    user: Option<String>,
    curl_config: &'static str,
}

impl Endpoint {
    pub(super) fn new(address: &str, service: &str, curl_config: &'static str) -> Result<Self> {
        let invalid = || anyhow!("invalid {service} URL");
        let mut url = Url::parse(address).map_err(|_| invalid())?;
        if !matches!(url.scheme(), "http" | "https") || url.host().is_none() {
            return Err(invalid());
        }
        let user = (!url.username().is_empty() || url.password().is_some())
            .then(|| format!("{}:{}", url.username(), url.password().unwrap_or_default()));
        url.set_username("").map_err(|()| invalid())?;
        url.set_password(None).map_err(|()| invalid())?;
        Ok(Self {
            url,
            user,
            curl_config,
        })
    }

    pub(super) fn address(&self) -> &str {
        self.url.as_str().trim_end_matches('/')
    }

    pub(super) fn route(&self, path: &[&str]) -> Url {
        let mut url = self.url.clone();
        url.set_query(None);
        url.set_fragment(None);
        url.path_segments_mut()
            .expect("HTTP URL has a path")
            .pop_if_empty()
            .extend(path);
        url
    }

    pub(super) fn send<T: HttpSendBody>(
        &self,
        client: &HttpClient,
        mut request: Request<T>,
        timeout: HttpTimeout,
    ) -> Result<Response<HttpBody>> {
        configure(
            self.curl_config,
            self.user.as_deref(),
            request.headers_mut(),
        )?;
        Ok(client.send(request, timeout)?)
    }
}

fn configure(name: &str, url_user: Option<&str>, headers: &mut HeaderMap) -> Result<()> {
    let configuration = env::var_os(name)
        .map(fs::read_to_string)
        .transpose()
        .with_context(|| format!("could not read {name}"))?
        .unwrap_or_default();
    let mut user = None;
    for line in configuration.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (option, value) = line
            .split_once(|c: char| c == '=' || c == ':' || c.is_whitespace())
            .context("malformed curl configuration")?;
        let value = value
            .trim_start_matches(|c: char| c == '=' || c == ':' || c.is_whitespace())
            .trim_end();
        let value = value
            .strip_prefix('"')
            .and_then(|value| value.strip_suffix('"'))
            .unwrap_or(value);
        match option.trim_start_matches('-') {
            "user" => user = Some(value),
            "header" => {
                let (header, value) = value
                    .split_once(':')
                    .context("curl header requires a name and value")?;
                headers.append(
                    HeaderName::from_bytes(header.trim().as_bytes())?,
                    HeaderValue::from_str(value.trim())?,
                );
            }
            _ => bail!("unsupported curl configuration option {option}"),
        }
    }
    if let Some(user) = url_user.or(user)
        && !headers.contains_key(AUTHORIZATION)
    {
        headers.insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Basic {}", STANDARD.encode(user)))?,
        );
    }
    Ok(())
}

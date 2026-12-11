use std::env;
use std::path::PathBuf;

use anyhow::{Result, anyhow};
use holbuild_core::http_types::{Request, Response};
use holbuild_core::{CurlConfig, HttpBody, HttpClient, HttpSendBody, HttpTimeout};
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
        let config = env::var_os(self.curl_config)
            .map(PathBuf::from)
            .map(|path| CurlConfig::read(&path))
            .transpose()?
            .unwrap_or_default();
        config.apply(request.headers_mut(), self.user.as_deref())?;
        Ok(client.send(request, config.timeouts(timeout))?)
    }
}

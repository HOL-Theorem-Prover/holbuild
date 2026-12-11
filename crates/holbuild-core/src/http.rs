use std::env;
use std::fs;
use std::io::{self, Read};
use std::sync::Arc;
use std::time::Duration;

use ureq::http::{Method, Request, Response, Uri};
use ureq::tls::{PemItem, RootCerts, TlsConfig, parse_pem};
use ureq::unversioned::resolver::DefaultResolver;
use ureq::unversioned::transport::{Connector as _, DefaultConnector};
use ureq::{Agent, AsSendBody, Body};

use crate::http_progress::ProgressConnector;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

/// A blocking HTTP pool. Give independently cancellable requests their own client.
#[derive(Clone)]
pub struct HttpClient {
    agent: Agent,
    head: Agent,
    port_exceptions: Vec<String>,
    invalid_ca_bundle: Option<Arc<str>>,
}

/// Request lifetime and read/write progress limits.
#[derive(Clone, Copy, Default)]
pub struct HttpTimeout {
    pub connect: Option<Duration>,
    pub total: Option<Duration>,
    pub stall: Option<Duration>,
}

impl HttpClient {
    #[must_use]
    pub fn new() -> Self {
        let (roots, invalid_ca_bundle) = match cache_roots() {
            Ok(roots) => (roots, None),
            Err(error) => (
                RootCerts::PlatformVerifier,
                Some(Arc::from(error.to_string())),
            ),
        };
        let port_exceptions = env::var("no_proxy")
            .or_else(|_| env::var("NO_PROXY"))
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|rule| proxy_host_port(rule).is_some())
            .map(str::to_owned)
            .collect();
        Self {
            agent: agent(roots.clone(), false),
            head: agent(roots, true),
            port_exceptions,
            invalid_ca_bundle,
        }
    }

    /// Abort socket I/O on every clone of this client and close its pool.
    pub fn cancel(self) {
        self.agent.shutdown();
        self.head.shutdown();
    }

    /// # Errors
    /// Returns transport and protocol failures. HTTP status remains part of the response.
    pub fn send(
        &self,
        request: Request<impl AsSendBody>,
        timeout: HttpTimeout,
    ) -> Result<Response<Body>, ureq::Error> {
        if request.uri().scheme_str() == Some("https")
            && let Some(message) = &self.invalid_ca_bundle
        {
            return Err(io::Error::other(format!("CURL_CA_BUNDLE: {message}")).into());
        }
        let direct = self
            .port_exceptions
            .iter()
            .any(|rule| matches_exception(rule, request.uri()));
        let agent = if request.method() == Method::HEAD {
            &self.head
        } else {
            &self.agent
        };
        let mut config = agent
            .configure_request(request)
            .timeout_connect(timeout.connect.or(Some(CONNECT_TIMEOUT)))
            .timeout_per_call(timeout.total)
            .timeout_per_read(timeout.stall)
            .timeout_per_write(timeout.stall);
        if direct {
            config = config.proxy(None);
        }
        agent.run(config.build())
    }
}

impl Default for HttpClient {
    fn default() -> Self {
        Self::new()
    }
}

fn agent(roots: RootCerts, head: bool) -> Agent {
    let config = Agent::config_builder()
        .http_status_as_error(false)
        .max_redirects(0)
        .max_idle_age(Duration::from_millis(3500))
        .max_idle_connections(if head { 0 } else { 64 })
        .max_idle_connections_per_host(64)
        .timeout_connect(Some(CONNECT_TIMEOUT))
        .timeout_resolve(Some(CONNECT_TIMEOUT))
        .tls_config(TlsConfig::builder().root_certs(roots).build())
        .build();
    Agent::with_parts(
        config,
        DefaultConnector::default().chain(ProgressConnector { head }),
        DefaultResolver::default(),
    )
}

fn cache_roots() -> Result<RootCerts, ureq::Error> {
    let Some(path) = env::var_os("CURL_CA_BUNDLE").filter(|path| !path.is_empty()) else {
        return Ok(RootCerts::PlatformVerifier);
    };
    let pem = fs::read(path)?;
    let mut certificates = Vec::new();
    for item in parse_pem(&pem) {
        if let PemItem::Certificate(certificate) = item? {
            certificates.push(certificate);
        }
    }
    if certificates.is_empty() {
        return Err(ureq::Error::Tls("bundle contains no PEM certificates"));
    }
    Ok(certificates.into())
}

fn proxy_host_port(rule: &str) -> Option<(&str, u16)> {
    let (host, port) = rule.rsplit_once(':')?;
    if host.contains(':') && !host.starts_with('[') {
        return None;
    }
    Some((host, port.parse().ok()?))
}

fn matches_exception(rule: &str, uri: &Uri) -> bool {
    let Some((pattern, port)) = proxy_host_port(rule) else {
        return false;
    };
    let default_port = if uri.scheme_str() == Some("https") {
        443
    } else {
        80
    };
    if uri.port_u16().unwrap_or(default_port) != port {
        return false;
    }
    let pattern = pattern.to_ascii_lowercase();
    let host = uri.host().unwrap_or("").to_ascii_lowercase();
    let suffix = pattern
        .strip_prefix("*.")
        .or_else(|| pattern.strip_prefix('.'));
    pattern == "*"
        || pattern == host
        || suffix.is_some_and(|suffix| {
            host.strip_suffix(suffix)
                .is_some_and(|prefix| prefix.ends_with('.'))
        })
}

/// Reads a bounded UTF-8 reply without accepting a truncated body.
///
/// # Errors
/// A body larger than the cap, invalid UTF-8 or an I/O failure.
pub fn read_http_text(body: impl Read, cap: u64) -> io::Result<String> {
    let mut result = String::new();
    if body
        .take(cap.saturating_add(1))
        .read_to_string(&mut result)? as u64
        > cap
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "remote reply exceeds size limit",
        ));
    }
    Ok(result)
}

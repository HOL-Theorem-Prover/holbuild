use std::io::{self, Read};
use std::time::Duration;

use ureq::http::{Request, Response};
use ureq::tls::{RootCerts, TlsConfig};
use ureq::{Agent, AsSendBody, Body};

/// Connections shared by a set of independently cancellable requests.
#[derive(Clone)]
pub struct HttpClient(Agent);

#[derive(Clone, Copy)]
pub struct HttpTimeout {
    pub total: Option<Duration>,
    pub stall: Option<Duration>,
}

impl HttpClient {
    #[must_use]
    pub fn new() -> Self {
        let config = Agent::config_builder()
            .http_status_as_error(false)
            .max_redirects(0)
            .timeout_connect(Some(Duration::from_secs(10)))
            .timeout_resolve(Some(Duration::from_secs(10)))
            .tls_config(
                TlsConfig::builder()
                    .root_certs(RootCerts::PlatformVerifier)
                    .build(),
            )
            .build();
        Self(config.into())
    }

    /// Closes active sockets and aborts connection attempts on all clones.
    pub fn cancel(self) {
        self.0.shutdown();
    }

    /// # Errors
    /// Returns transport and protocol failures. The response retains its HTTP status.
    pub fn send(
        &self,
        request: Request<impl AsSendBody>,
        timeout: HttpTimeout,
    ) -> Result<Response<Body>, ureq::Error> {
        let request = self
            .0
            .configure_request(request)
            .timeout_per_call(timeout.total)
            .timeout_per_read(timeout.stall)
            .timeout_per_write(timeout.stall)
            .timeout_recv_response(timeout.stall)
            .build();
        self.0.run(request)
    }
}

impl Default for HttpClient {
    fn default() -> Self {
        Self::new()
    }
}

/// # Errors
/// Returns invalid UTF-8, an oversized reply or a read failure.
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

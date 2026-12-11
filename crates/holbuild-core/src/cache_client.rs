use std::fmt;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use tempfile::NamedTempFile;
use ureq::http::header::{ACCEPT_ENCODING, CACHE_CONTROL, CONTENT_ENCODING, CONTENT_LENGTH};
use ureq::http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode};
use ureq::{AsSendBody, Body};

use crate::cache_breaker::CacheBreaker;
use crate::cache_wire::{check_digest, remote_action_key};
use crate::{CacheDiscovery, CacheNode, CacheRing, CurlConfig, HttpClient, HttpTimeout};
use crate::{RemoteAction, file_sha256, read_http_text};

const STALL: Duration = Duration::from_secs(30);
const TOTAL: Duration = Duration::from_mins(30);
const LARGE_BLOB: u64 = 64 * 1024 * 1024;
const SPEC_LIMIT: u64 = 64 * 1024 * 1024;
const ACTION_LIMIT: u64 = 64 * 1024 * 1024;
const REPAIR_ATTEMPTS: usize = 3;
static PROBE_SLOTS: AtomicUsize = AtomicUsize::new(16);

/// Shared blocking transport for a Bazel HTTP cache ring.
pub struct CacheClient {
    http: HttpClient,
    ring: CacheRing,
    discovery: Option<Arc<CacheDiscovery>>,
    config: Option<CurlConfig>,
    breaker: Mutex<CacheBreaker>,
    trace: bool,
    worker_retry: Option<WorkerRetry>,
}

/// How far to walk the ring and whether to bypass stale proxies.
#[derive(Clone, Copy, Default)]
pub struct CacheRead {
    pub required: bool,
    pub revalidate: bool,
}

struct Object<'a> {
    kind: &'static str,
    digest: &'a str,
    stall: Duration,
}

impl<'a> Object<'a> {
    fn action(digest: &'a str) -> Self {
        Self {
            kind: "ac",
            digest,
            stall: STALL,
        }
    }

    fn blob(digest: &'a str, size: Option<u64>) -> Self {
        let stall = if size.is_some_and(|size| size >= LARGE_BLOB) {
            Duration::from_mins(2)
        } else {
            STALL
        };
        Self {
            kind: "cas",
            digest,
            stall,
        }
    }

    fn url(&self, node: &CacheNode) -> String {
        format!("{}/{}/{}", node.identity(), self.kind, self.digest)
    }
}

impl CacheClient {
    /// A separate request pool that can be cancelled without interrupting demand reads.
    #[must_use]
    pub fn with_transport(&self, http: HttpClient) -> Self {
        Self {
            http,
            ring: self.ring.clone(),
            discovery: self.discovery.clone(),
            config: self.config.clone(),
            breaker: Mutex::default(),
            trace: self.trace,
            worker_retry: self.worker_retry.clone(),
        }
    }

    #[must_use]
    pub fn endpoint_key(&self) -> String {
        let endpoints: Vec<_> = self
            .ring
            .permanent()
            .iter()
            .map(CacheNode::identity)
            .collect();
        crate::sha256_hex(endpoints.join(","))
    }

    #[must_use]
    pub fn new(
        ring: CacheRing,
        config: Option<CurlConfig>,
        discovery: Option<CacheDiscovery>,
    ) -> Self {
        let trace = std::env::var("HOLBUILD_CACHE_TRACE").is_ok_and(|value| value != "0");
        Self {
            http: HttpClient::new(),
            ring,
            discovery: discovery.map(Arc::new),
            config,
            breaker: Mutex::default(),
            trace,
            worker_retry: None,
        }
    }

    /// Controls one-node outage retries for worker requests.
    pub fn retry_worker_requests(&mut self, cancelled: impl Fn() -> bool + Send + Sync + 'static) {
        let delays = std::env::var("HOLBUILD_TEST_CACHE_RETRY_DELAYS").map_or_else(
            |_| vec![1, 2, 4, 8, 15, 15, 15, 15, 15],
            |text| {
                text.split(',')
                    .filter_map(|delay| delay.parse().ok())
                    .collect()
            },
        );
        self.worker_retry = Some(WorkerRetry {
            delays: delays.into_iter().map(Duration::from_secs).collect(),
            cancelled: Arc::new(cancelled),
        });
    }

    /// # Errors
    /// HTTP errors, malformed action envelopes, and required cache reads interrupted by outages.
    pub fn get_action(
        &self,
        key: &str,
        policy: CacheRead,
        accept: impl Fn(&RemoteAction) -> bool,
    ) -> io::Result<Option<RemoteAction>> {
        self.lookup_action(key, policy, false, accept)
    }

    /// Looks up an action and allows the caller to report an outage on an optional read.
    ///
    /// # Errors
    /// HTTP errors, malformed action envelopes, and exhausted transport attempts.
    pub fn get_action_reporting_outages(
        &self,
        key: &str,
        policy: CacheRead,
        accept: impl Fn(&RemoteAction) -> bool,
    ) -> io::Result<Option<RemoteAction>> {
        self.lookup_action(key, policy, true, accept)
    }

    fn lookup_action(
        &self,
        key: &str,
        policy: CacheRead,
        report_outages: bool,
        accept: impl Fn(&RemoteAction) -> bool,
    ) -> io::Result<Option<RemoteAction>> {
        let digest = remote_action_key(key);
        let object = Object::action(&digest);
        let mut rejected = false;
        let mut read = |policy| {
            self.read(
                &object,
                &Method::GET,
                policy,
                report_outages,
                || None,
                |response| {
                    let body = response.into_body().into_reader();
                    let record = RemoteAction::parse(&read_http_text(body, ACTION_LIMIT)?)?;
                    let usable = accept(&record);
                    rejected |= !usable;
                    Ok(usable.then_some(record))
                },
            )
        };
        let result = read(policy)?;
        if result.is_none() && rejected && !policy.revalidate {
            return self.lookup_action(
                key,
                CacheRead {
                    revalidate: true,
                    ..policy
                },
                report_outages,
                accept,
            );
        }
        Ok(result)
    }

    /// # Errors
    /// Returns HTTP and integrity errors. A missing blob leaves `dst` untouched.
    pub fn fetch_blob(&self, digest: &str, size: Option<u64>, dst: &Path) -> io::Result<bool> {
        check_digest(digest)?;
        let object = Object::blob(digest, size);
        let policy = CacheRead {
            required: true,
            revalidate: false,
        };
        let downloaded = self.read(
            &object,
            &Method::GET,
            policy,
            true,
            || None,
            |response| {
                let compressed = response
                    .headers()
                    .get(CONTENT_ENCODING)
                    .is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(b"zstd"));
                let body = response.into_body().into_reader();
                let dir = dst
                    .parent()
                    .filter(|path| !path.as_os_str().is_empty())
                    .unwrap_or(Path::new("."));
                fs::create_dir_all(dir)?;
                let mut file = NamedTempFile::new_in(dir)?;
                let written = if compressed {
                    decode(
                        zstd::stream::read::Decoder::new(body)?,
                        size,
                        file.as_file_mut(),
                    )?
                } else {
                    decode(body, size, file.as_file_mut())?
                };
                if size.is_some_and(|size| written != size) {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("downloaded blob size mismatch: {digest}"),
                    ));
                }
                if file_sha256(file.path())? != digest {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("downloaded blob SHA256 mismatch: {digest}"),
                    ));
                }
                if self.trace {
                    let encoding = if compressed { "zstd" } else { "identity" };
                    eprintln!("holbuild: remote cache decode cas/{digest} {encoding}");
                }
                Ok(Some(file))
            },
        )?;
        let Some(file) = downloaded else {
            return Ok(false);
        };
        file.persist(dst)?;
        Ok(true)
    }

    /// Returns the active cache URLs, including any locally configured URL credentials.
    #[must_use]
    pub fn active_urls(&self) -> String {
        self.nodes()
            .iter()
            .map(CacheNode::configured_url)
            .collect::<Vec<_>>()
            .join(",")
    }

    /// Reads an action spec from the old CAS layout or the compressed action-cache layout.
    ///
    /// # Errors
    /// Invalid objects or permanent HTTP errors are returned directly. A required read
    /// with transport errors, HTTP 429 or 5xx returns `WouldBlock` after failover.
    pub fn fetch_spec(&self, digest: &str) -> io::Result<Option<String>> {
        check_digest(digest)?;
        let nodes = self.nodes();
        let plain = Object::blob(digest, None);
        if let Some(text) = self.read_spec_routes(&nodes, &plain, false)? {
            return Ok(Some(text));
        }
        let key = crate::sha256_hex(format!("holbuild-zstd-blob-v1\n{digest}\n"));
        self.read_spec_routes(&nodes, &Object::action(&key), true)
    }

    fn read_spec_routes(
        &self,
        nodes: &[CacheNode],
        object: &Object<'_>,
        compressed: bool,
    ) -> io::Result<Option<String>> {
        let mut outage = None;
        for node in self.ring.ranked(nodes, object.digest) {
            let response = self.request(
                object,
                node,
                &Method::GET,
                read_headers(object, CacheRead::default()),
                (),
            );
            match response {
                Ok(response) if response.status() == StatusCode::OK => {
                    let zstd = compressed
                        || response
                            .headers()
                            .get(CONTENT_ENCODING)
                            .is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(b"zstd"));
                    let reader = response.into_body().into_reader();
                    let text = if zstd {
                        read_http_text(zstd::stream::read::Decoder::new(reader)?, SPEC_LIMIT)
                    } else {
                        read_http_text(reader, SPEC_LIMIT)
                    };
                    match text {
                        Ok(text) => return Ok(Some(text)),
                        Err(error) => {
                            match body_failure::<String>(object, node, &Method::GET, error) {
                                Attempt::Transport(message) => outage = Some(message),
                                error => return error.value(),
                            }
                        }
                    }
                }
                other => match from_response::<String>(object, node, &Method::GET, other) {
                    Attempt::Miss => (),
                    Attempt::Transport(message) => outage = Some(message),
                    Attempt::Transient(error) => outage = Some(error),
                    error => return error.value(),
                },
            }
        }
        outage.map_or(Ok(None), |why| {
            Err(io::Error::new(io::ErrorKind::WouldBlock, why))
        })
    }

    /// Confirms a CAS payload can be read before skipping a repair upload.
    /// A transport outage leaves the payload unconfirmed.
    ///
    /// # Errors
    /// HTTP errors other than temporary server failures, or an invalid digest.
    pub fn confirm_blob_payload(&self, digest: &str, size: u64) -> io::Result<bool> {
        let result = self.blob_payload_present(digest, size, false);
        match result {
            Ok(found) => Ok(found),
            Err(error)
                if error
                    .get_ref()
                    .is_some_and(<dyn std::error::Error + Send + Sync>::is::<CacheUnavailable>) =>
            {
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }

    /// Checks the whole payload, including when a node answers HEAD for a lost blob.
    /// A required read searches for a copy on the ring and reports an outage if
    /// the cache cannot establish the payload is gone.
    ///
    /// # Errors
    /// Returns HTTP and transport errors or an invalid digest.
    pub fn blob_payload_present(
        &self,
        digest: &str,
        size: u64,
        required: bool,
    ) -> io::Result<bool> {
        check_digest(digest)?;
        self.read(
            &Object::blob(digest, Some(size)),
            &Method::GET,
            CacheRead {
                required,
                revalidate: false,
            },
            true,
            || None,
            |response| {
                io::copy(&mut response.into_body().into_reader(), &mut io::sink())?;
                Ok(Some(()))
            },
        )
        .map(|found| found.is_some())
    }

    /// Checks that every blob named by an action is available.
    ///
    /// # Errors
    /// Returns transport or metadata errors when the read policy requires it.
    pub fn has_blobs(&self, action: &RemoteAction, policy: CacheRead) -> io::Result<bool> {
        for blob in &action.blobs {
            if !self.head_blob(blob.digest(), policy)? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// # Errors
    /// HTTP errors or an invalid digest.
    pub fn head_blob(&self, digest: &str, policy: CacheRead) -> io::Result<bool> {
        check_digest(digest)?;
        Ok(self
            .read(
                &Object::blob(digest, None),
                &Method::HEAD,
                policy,
                false,
                || Some(()),
                |_| Ok(Some(())),
            )?
            .is_some())
    }

    /// # Errors
    /// HTTP errors, I/O errors or a source with a different digest.
    pub fn put_blob(&self, digest: &str, src: &Path) -> io::Result<bool> {
        self.write_blob(digest, src, || false)
    }

    /// Sends a blob even when the cache already has it, waiting for transient write failures.
    /// Returns false if the caller stops waiting or the cache circuit is open.
    ///
    /// # Errors
    /// HTTP, transport or source file errors.
    pub fn put_blob_wait(
        &self,
        digest: &str,
        src: &Path,
        keep_waiting: impl Fn() -> bool,
    ) -> io::Result<bool> {
        self.write_blob(digest, src, keep_waiting)
    }

    fn write_blob(
        &self,
        digest: &str,
        src: &Path,
        keep_waiting: impl Fn() -> bool,
    ) -> io::Result<bool> {
        check_digest(digest)?;
        let actual = file_sha256(src)?;
        if actual != digest {
            return Err(io::Error::other(format!(
                "blob SHA256 mismatch: expected {digest} got {actual}"
            )));
        }
        let mut compressed = NamedTempFile::new()?;
        let size = encode_frames(File::open(src)?, compressed.as_file_mut())?;
        let mut headers = HeaderMap::new();
        add_header(&mut headers, CONTENT_ENCODING, "zstd")?;
        add_header(&mut headers, "x-digest-sizebytes", &size.to_string())?;
        add_header(
            &mut headers,
            CONTENT_LENGTH,
            &compressed.as_file().metadata()?.len().to_string(),
        )?;
        let object = Object::blob(digest, None);
        loop {
            let outcome = self.put(&object, &headers, || File::open(compressed.path()));
            if !outcome.retryable_write() || !keep_waiting() {
                return Ok(outcome.value()?.is_some());
            }
            thread::sleep(Duration::from_secs(1));
        }
    }

    /// Writes a remote envelope. The caller decides which existing records may be replaced.
    ///
    /// # Errors
    /// HTTP or transport errors.
    pub fn put_action(&self, key: &str, action: &RemoteAction) -> io::Result<bool> {
        let text = action.render();
        let outcome = self.put(
            &Object::action(&remote_action_key(key)),
            &HeaderMap::new(),
            || Ok(text.as_bytes()),
        );
        Ok(outcome.value()?.is_some())
    }

    /// Replaces compatible resident records without tripping the cache breaker.
    /// Returns the first malformed record or failed replacement, if any.
    ///
    /// # Panics
    /// Panics if the cache breaker mutex is poisoned.
    pub fn repair_action_replicas(
        &self,
        key: &str,
        action: &RemoteAction,
        should_replace: impl Fn(&RemoteAction) -> io::Result<bool>,
    ) -> Option<io::Error> {
        if self.breaker.lock().expect("cache breaker").tripped() {
            return None;
        }
        let digest = remote_action_key(key);
        let object = Object::action(&digest);
        let nodes = self.nodes();
        let text = action.render();
        let mut failure = None;
        for node in self.ring.ranked(&nodes, &digest) {
            if let Err(error) = self.repair_replica(&object, node, text.as_bytes(), &should_replace)
                && failure.is_none()
            {
                failure = Some(io::Error::other(format!(
                    "could not reconcile cache replica {}: {error}",
                    object.url(node)
                )));
            }
        }
        failure
    }

    fn repair_replica(
        &self,
        object: &Object<'_>,
        node: &CacheNode,
        text: &[u8],
        should_replace: &impl Fn(&RemoteAction) -> io::Result<bool>,
    ) -> io::Result<()> {
        for attempt in 0..=REPAIR_ATTEMPTS {
            let response = match self.request(object, node, &Method::GET, HeaderMap::new(), ()) {
                Ok(response) if response.status() == StatusCode::OK => response,
                Ok(response) => {
                    drain_response(response);
                    return Ok(());
                }
                Err(_) => return Ok(()),
            };
            let resident = RemoteAction::parse(&read_http_text(
                response.into_body().into_reader(),
                ACTION_LIMIT,
            )?)?;
            if !should_replace(&resident)? {
                return Ok(());
            }
            if attempt == REPAIR_ATTEMPTS {
                return Err(io::Error::other(
                    "weaker timeout contract remains after repair",
                ));
            }
            let answer = self
                .request(object, node, &Method::PUT, HeaderMap::new(), text)
                .and_then(check_repair_response);
            if attempt + 1 == REPAIR_ATTEMPTS {
                answer?;
            }
        }
        Ok(())
    }

    fn nodes(&self) -> Vec<CacheNode> {
        self.discovery.as_ref().map_or_else(
            || self.ring.permanent().to_vec(),
            |discovery| discovery.nodes(&self.http, &self.ring, self.config.is_some()),
        )
    }

    fn read<T>(
        &self,
        object: &Object<'_>,
        method: &Method,
        policy: CacheRead,
        report_outages: bool,
        complete_probe: impl Fn() -> Option<T>,
        mut use_response: impl FnMut(Response<Body>) -> io::Result<Option<T>>,
    ) -> io::Result<Option<T>> {
        let Some(ticket) = self
            .breaker
            .lock()
            .expect("cache breaker")
            .admit(Instant::now())
        else {
            if policy.required
                && let Some(node) = self.ring.permanent().first()
            {
                let url = object.url(node);
                return Err(io::Error::other(format!(
                    "the remote cache is disabled after repeated failures; not sent: {method} {url}"
                )));
            }
            return Ok(None);
        };
        let nodes = self.nodes();
        let routes = self.ring.ranked(&nodes, object.digest);
        let ask =
            |node: &CacheNode| self.request(object, node, method, read_headers(object, policy), ());
        let outcome = read_routes(
            &routes,
            policy.required,
            self.worker_retry.is_none(),
            complete_probe,
            |node| {
                self.retry(routes.len(), || match ask(node) {
                    Ok(response) if response.status() == StatusCode::OK => use_response(response)
                        .map_or_else(
                            |error| body_failure(object, node, method, error),
                            |result| {
                                if result.is_none() && self.trace {
                                    eprintln!(
                                        "holbuild: remote cache {method} {}: entry passed over",
                                        object.url(node)
                                    );
                                }
                                result.map_or(Attempt::Rejected, Attempt::Hit)
                            },
                        ),
                    other => from_response(object, node, method, other),
                })
            },
            |node| {
                let response = self.request(
                    object,
                    node,
                    &Method::HEAD,
                    read_headers(object, policy),
                    (),
                );
                if response
                    .as_ref()
                    .is_ok_and(|reply| reply.status() == StatusCode::OK)
                {
                    Attempt::Hit(())
                } else {
                    from_response(object, node, &Method::HEAD, response)
                }
            },
        );
        self.breaker.lock().expect("cache breaker").record(
            ticket,
            outcome.transport_error(),
            Instant::now(),
        );
        if self.worker_retry.is_none()
            && !policy.required
            && !report_outages
            && outcome.retryable_write()
        {
            return Ok(None);
        }
        outcome.value()
    }

    fn put<B: AsSendBody>(
        &self,
        object: &Object<'_>,
        headers: &HeaderMap,
        body: impl Fn() -> io::Result<B>,
    ) -> Attempt<()> {
        let Some(ticket) = self
            .breaker
            .lock()
            .expect("cache breaker")
            .admit(Instant::now())
        else {
            return Attempt::Miss;
        };
        let nodes = self.nodes();
        let routes = self.ring.ranked(&nodes, object.digest);
        let outcome = write_routes(&routes, |node| {
            self.retry(routes.len(), || {
                let body = match body() {
                    Ok(body) => body,
                    Err(error) => return Attempt::Invalid(error),
                };
                match self.request(object, node, &Method::PUT, headers.clone(), body) {
                    Ok(response) if matches!(response.status().as_u16(), 200 | 201 | 204) => {
                        drain_response(response);
                        Attempt::Hit(())
                    }
                    other => from_response(object, node, &Method::PUT, other),
                }
            })
        });
        self.breaker.lock().expect("cache breaker").record(
            ticket,
            outcome.transport_error(),
            Instant::now(),
        );
        outcome
    }

    fn retry<T>(&self, routes: usize, mut run: impl FnMut() -> Attempt<T>) -> Attempt<T> {
        let start = Instant::now();
        let mut outcome = run();
        let Some(retry) = self.worker_retry.as_ref().filter(|_| routes == 1) else {
            return outcome;
        };
        let window: Duration = retry.delays.iter().sum();
        for delay in &retry.delays {
            let Some(error) = outcome.outage() else {
                break;
            };
            if (retry.cancelled)() || start.elapsed().saturating_add(*delay) > window {
                break;
            }
            eprintln!(
                "holbuild: remote cache {} {}; retrying in {} s",
                error.request,
                error.cause,
                delay.as_secs()
            );
            let end = Instant::now() + *delay;
            while !(retry.cancelled)() {
                let left = end.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break;
                }
                thread::sleep(left.min(Duration::from_secs(1)));
            }
            if (retry.cancelled)() {
                break;
            }
            outcome = run();
        }
        outcome
    }

    fn request(
        &self,
        object: &Object<'_>,
        node: &CacheNode,
        method: &Method,
        mut headers: HeaderMap,
        body: impl AsSendBody,
    ) -> io::Result<Response<Body>> {
        let url = object.url(node);
        let defaults = CurlConfig::default();
        let config = self.config.as_ref().unwrap_or(&defaults);
        config.apply(&mut headers, node.userinfo())?;
        let upload_bytes = content_length(&headers);
        let mut request = Request::builder()
            .method(method.clone())
            .uri(&url)
            .body(body)
            .map_err(io::Error::other)?;
        *request.headers_mut() = headers;
        let start = Instant::now();
        let result = self
            .http
            .send(
                request,
                config.timeouts(HttpTimeout {
                    connect: None,
                    total: Some(TOTAL),
                    stall: Some(object.stall),
                }),
            )
            .map_err(io::Error::other);
        if self.trace {
            let outcome = match &result {
                Ok(response) => {
                    let status = response.status().as_u16();
                    let bytes = match *method {
                        Method::HEAD => 0,
                        Method::PUT => upload_bytes,
                        _ => content_length(response.headers()),
                    };
                    format!("{status} bytes={bytes}")
                }
                Err(error) => format!("failed: {error}"),
            };
            eprintln!(
                "holbuild: remote cache {method} {url} wall={}ms {outcome}",
                start.elapsed().as_millis()
            );
        }
        result
    }
}

fn content_length(headers: &HeaderMap) -> u64 {
    headers
        .get(CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse().ok())
        .unwrap_or_default()
}

#[derive(Clone)]
struct WorkerRetry {
    delays: Vec<Duration>,
    cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
}

/// An unanswered cache request or a temporary HTTP failure.
#[derive(Debug)]
pub struct CacheUnavailable {
    request: String,
    cause: Outage,
}

#[derive(Debug)]
enum Outage {
    Transport(String),
    Status(u16),
}

impl fmt::Display for Outage {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Transport(error) => write!(out, "got no answer: {error}"),
            Self::Status(code) => write!(out, "answered HTTP {code}"),
        }
    }
}

impl fmt::Display for CacheUnavailable {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.cause {
            Outage::Transport(error) => write!(
                out,
                "no answer from the remote cache to {}: {error}",
                self.request
            ),
            Outage::Status(code) => write!(
                out,
                "remote cache server error: HTTP {code} for {}",
                self.request
            ),
        }
    }
}

impl std::error::Error for CacheUnavailable {}

enum Attempt<T> {
    Hit(T),
    Miss,
    Rejected,
    Transport(CacheUnavailable),
    Transient(CacheUnavailable),
    Invalid(io::Error),
}

impl<T> Attempt<T> {
    fn transport_error(&self) -> Option<&str> {
        if let Self::Transport(CacheUnavailable {
            cause: Outage::Transport(message),
            ..
        }) = self
        {
            Some(message)
        } else {
            None
        }
    }

    fn outage(&self) -> Option<&CacheUnavailable> {
        match self {
            Self::Transport(error) | Self::Transient(error) => Some(error),
            _ => None,
        }
    }

    fn transient_http(&self) -> bool {
        matches!(self, Self::Transient(_))
    }

    fn retryable_write(&self) -> bool {
        matches!(self, Self::Miss | Self::Transport(_) | Self::Transient(_))
    }

    fn value(self) -> io::Result<Option<T>> {
        match self {
            Self::Hit(result) => Ok(Some(result)),
            Self::Miss | Self::Rejected => Ok(None),
            Self::Transport(error) | Self::Transient(error) => Err(io::Error::other(error)),
            Self::Invalid(error) => Err(error),
        }
    }
}

fn read_routes<T>(
    nodes: &[&CacheNode],
    required: bool,
    retry_transient_once: bool,
    complete_probe: impl Fn() -> Option<T>,
    mut ask: impl FnMut(&CacheNode) -> Attempt<T>,
    probe: impl Fn(&CacheNode) -> Attempt<()> + Sync,
) -> Attempt<T> {
    let mut misses = 0;
    let mut rejected = false;
    let mut failure = None;
    let mut probes = Vec::new().into_iter();
    for (index, node) in nodes.iter().enumerate() {
        let mut answer = match probes.next() {
            Some(Attempt::Hit(())) => complete_probe().map_or_else(|| ask(node), Attempt::Hit),
            None => ask(node),
            Some(Attempt::Miss) => Attempt::Miss,
            Some(Attempt::Transport(message)) => Attempt::Transport(message),
            Some(Attempt::Transient(error)) => Attempt::Transient(error),
            Some(Attempt::Invalid(error)) => Attempt::Invalid(error),
            Some(Attempt::Rejected) => unreachable!(),
        };
        if retry_transient_once && nodes.len() == 1 && answer.transient_http() {
            answer = ask(node);
        }
        match answer {
            Attempt::Miss if !required && !rejected => return Attempt::Miss,
            Attempt::Miss => {
                misses += 1;
                if misses == 2 {
                    probes = probe_nodes(&nodes[index + 1..], &probe).into_iter();
                }
            }
            Attempt::Rejected => rejected = true,
            Attempt::Transport(_) | Attempt::Transient(_) => failure = Some(answer),
            other => return other,
        }
    }
    if (misses != 0 || rejected) && !required {
        Attempt::Miss
    } else {
        failure.unwrap_or(Attempt::Miss)
    }
}

fn probe_nodes(
    nodes: &[&CacheNode],
    probe: &(impl Fn(&CacheNode) -> Attempt<()> + Sync),
) -> Vec<Attempt<()>> {
    let next = AtomicUsize::new(0);
    let results: Vec<_> = (0..nodes.len())
        .map(|_| Mutex::new(Attempt::Miss))
        .collect();
    let work = || {
        loop {
            let index = next.fetch_add(1, Ordering::Relaxed);
            let Some(node) = nodes.get(index) else {
                break;
            };
            *results[index].lock().expect("probe result") = probe(node);
        }
    };
    let helpers = nodes.len().saturating_sub(1);
    let slots = PROBE_SLOTS
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |free| {
            Some(free - free.min(helpers))
        })
        .expect("probe slots")
        .min(helpers);
    thread::scope(|scope| {
        for _ in 0..slots {
            scope.spawn(work);
        }
        work();
    });
    PROBE_SLOTS.fetch_add(slots, Ordering::Relaxed);
    results
        .into_iter()
        .map(|result| result.into_inner().expect("probe result"))
        .collect()
}

fn write_routes<T>(
    nodes: &[&CacheNode],
    mut ask: impl FnMut(&CacheNode) -> Attempt<T>,
) -> Attempt<T> {
    let mut answered = false;
    let mut last = Attempt::Miss;
    for (index, node) in nodes.iter().enumerate() {
        let mut result = ask(node);
        if nodes.len() == 1 && result.transient_http() {
            result = ask(node);
        }
        match result {
            Attempt::Transport(_) => {}
            Attempt::Transient(_) => answered = true,
            other => return other,
        }
        last = result;
        if answered && index >= 1 {
            break;
        }
    }
    last
}

fn read_headers(object: &Object<'_>, policy: CacheRead) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if policy.revalidate {
        headers.insert(CACHE_CONTROL, HeaderValue::from_static("no-cache"));
    }
    if object.kind == "cas" {
        headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("zstd"));
    }
    headers
}

fn body_failure<T>(
    object: &Object<'_>,
    node: &CacheNode,
    method: &Method,
    error: io::Error,
) -> Attempt<T> {
    if matches!(
        error.kind(),
        io::ErrorKind::TimedOut
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::BrokenPipe
    ) || error
        .get_ref()
        .is_some_and(<dyn std::error::Error + Send + Sync>::is::<ureq::Error>)
    {
        return Attempt::Transport(CacheUnavailable {
            request: format!("{method} {}", object.url(node)),
            cause: Outage::Transport(error.to_string()),
        });
    }
    Attempt::Invalid(error)
}

fn drain_response(response: Response<Body>) -> StatusCode {
    let status = response.status();
    let mut reader = response.into_body().into_reader().take(16384);
    let _ = io::copy(&mut reader, &mut io::sink());
    status
}

fn check_repair_response(response: Response<Body>) -> io::Result<()> {
    let status = drain_response(response).as_u16();
    match status {
        200 | 201 | 204 => Ok(()),
        _ => Err(io::Error::other(format!("HTTP {status} during repair"))),
    }
}

fn from_response<T>(
    object: &Object<'_>,
    node: &CacheNode,
    method: &Method,
    result: io::Result<Response<Body>>,
) -> Attempt<T> {
    let url = object.url(node);
    let response = match result {
        Ok(response) => response,
        Err(error) => {
            return Attempt::Transport(CacheUnavailable {
                request: format!("{method} {url}"),
                cause: Outage::Transport(error.to_string()),
            });
        }
    };
    let status = drain_response(response);
    if status == StatusCode::NOT_FOUND && method != Method::PUT {
        return Attempt::Miss;
    }
    if status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error() {
        Attempt::Transient(CacheUnavailable {
            request: format!("{method} {url}"),
            cause: Outage::Status(status.as_u16()),
        })
    } else {
        Attempt::Invalid(io::Error::other(format!(
            "HTTP {} from {url}",
            status.as_u16()
        )))
    }
}

fn add_header(
    headers: &mut HeaderMap,
    name: impl ureq::http::header::IntoHeaderName,
    value: &str,
) -> io::Result<()> {
    headers.insert(
        name,
        HeaderValue::from_str(value).map_err(io::Error::other)?,
    );
    Ok(())
}

fn decode(mut source: impl Read, expected: Option<u64>, target: &mut File) -> io::Result<u64> {
    if let Some(expected) = expected {
        io::copy(&mut source.take(expected.saturating_add(1)), target)
    } else {
        io::copy(&mut source, target)
    }
}

fn encode_frames(mut source: impl Read, mut target: impl Write) -> io::Result<u64> {
    let mut buffer = vec![0; 1 << 20];
    let mut encoder = zstd::bulk::Compressor::new(1)?;
    let mut size = 0;
    loop {
        let read = source.read(&mut buffer)?;
        if read == 0 && size != 0 {
            return Ok(size);
        }
        target.write_all(&encoder.compress(&buffer[..read])?)?;
        size += read as u64;
        if read == 0 {
            return Ok(size);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::io::{self, Cursor};
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::{
        Attempt, CacheNode, CacheRing, CacheUnavailable, Outage, decode, encode_frames,
        read_routes, write_routes,
    };

    #[test]
    fn required_reads_probe_every_replica_but_only_get_an_existing_blob() {
        let nodes = six_cache_nodes();
        let ring = CacheRing::new(nodes, Vec::new());
        let routes = ring.ranked(ring.permanent(), "join-window");
        let calls = AtomicUsize::new(0);
        let request = |node: &CacheNode| {
            calls.fetch_add(1, Ordering::Relaxed);
            if node == *routes.last().unwrap() {
                Attempt::Hit(())
            } else {
                Attempt::Miss
            }
        };
        for (required, head, expected) in [(false, false, 1), (true, false, 7), (true, true, 6)] {
            calls.store(0, Ordering::Relaxed);
            let result = read_routes(
                &routes,
                required,
                true,
                || head.then_some(()),
                request,
                request,
            );
            assert_eq!(result.value().unwrap().is_some(), required);
            assert_eq!(calls.load(Ordering::Relaxed), expected);
        }
    }

    #[test]
    fn writes_only_pass_two_replicas_when_neither_answered() {
        let nodes = six_cache_nodes();
        let routes: Vec<_> = nodes.iter().collect();
        for (answers_second, expected) in [(true, 2), (false, 3)] {
            let mut requests = 0;
            let result = write_routes(&routes, |_| {
                requests += 1;
                match requests {
                    2 if answers_second => Attempt::Transient(CacheUnavailable {
                        request: "PUT".to_owned(),
                        cause: Outage::Status(503),
                    }),
                    3 => Attempt::Hit(()),
                    _ => Attempt::Transport(CacheUnavailable {
                        request: "PUT".to_owned(),
                        cause: Outage::Transport("connection refused".to_owned()),
                    }),
                }
            });
            assert_eq!(requests, expected);
            assert_eq!(result.value().is_ok(), !answers_second);
        }
    }

    fn six_cache_nodes() -> Vec<CacheNode> {
        CacheNode::parse_list(
            "https://a.example,https://b.example,https://localhost:4403,https://localhost:4404,https://localhost:4405,https://localhost:4406",
        )
        .unwrap()
    }

    #[test]
    fn sized_frames_round_trip_empty_small_and_large_blobs() {
        let large: Vec<_> = (0_u8..=u8::MAX).cycle().take((3 << 20) + 1).collect();
        for data in [b"".as_slice(), b"abc", &large] {
            let mut encoded = Vec::new();
            assert_eq!(
                encode_frames(data, &mut encoded).unwrap(),
                data.len() as u64
            );
            let out = tempfile::NamedTempFile::new().unwrap();
            let mut file = out.reopen().unwrap();
            let input = zstd::stream::read::Decoder::new(Cursor::new(encoded)).unwrap();
            assert_eq!(decode(input, None, &mut file).unwrap(), data.len() as u64);
            assert_eq!(fs::read(out.path()).unwrap(), data);
        }
    }

    #[test]
    fn zstd_decoder_rejects_plain_and_truncated_data() {
        let mut truncated = zstd::bulk::compress(b"three", 1).unwrap();
        truncated.pop();
        for encoded in [b"abc".as_slice(), &truncated] {
            let mut input = zstd::stream::read::Decoder::new(encoded).unwrap();
            assert!(io::copy(&mut input, &mut io::sink()).is_err());
        }
    }

    #[test]
    fn zstd_decoder_accepts_a_stream_without_a_content_size() {
        let data = b"no content size";
        let encoded = zstd::stream::encode_all(data.as_slice(), 1).unwrap();
        let mut output = tempfile::NamedTempFile::new().unwrap();
        let input = zstd::stream::read::Decoder::new(encoded.as_slice()).unwrap();
        assert_eq!(
            decode(input, None, output.as_file_mut()).unwrap(),
            data.len() as u64
        );
        assert_eq!(fs::read(output.path()).unwrap(), data);
    }
}

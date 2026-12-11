use std::io;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use ureq::http::Request;

use crate::{CacheNode, CacheRing, CurlConfig, HttpClient, HttpTimeout, read_http_text};

const REFRESH: Duration = Duration::from_secs(30);
const STALE: Duration = Duration::from_secs(60);

/// Credentials for the discovery endpoint are independent of cache credentials.
pub struct CacheDiscovery {
    endpoint: String,
    allowed: Vec<CacheNode>,
    config: CurlConfig,
    state: Mutex<Snapshot>,
}

#[derive(Default)]
struct Snapshot {
    refreshing: bool,
    attempted: Option<Instant>,
    last_complete: Option<(Instant, Vec<CacheNode>)>,
}

impl Snapshot {
    fn begin_refresh(&mut self, now: Instant) -> bool {
        if self.refreshing
            || self
                .attempted
                .is_some_and(|last| now.duration_since(last) < REFRESH)
        {
            return false;
        }
        self.attempted = Some(now);
        self.refreshing = true;
        true
    }

    fn complete_refresh(&mut self, now: Instant, nodes: Option<Vec<CacheNode>>) {
        self.refreshing = false;
        if let Some(nodes) = nodes {
            self.last_complete = Some((now, nodes));
        }
    }

    fn members<'a>(&'a self, now: Instant, ring: &'a CacheRing) -> &'a [CacheNode] {
        self.last_complete
            .as_ref()
            .filter(|(at, _)| now.duration_since(*at) < STALE)
            .map_or_else(|| ring.permanent(), |(_, members)| members.as_slice())
    }
}

impl CacheDiscovery {
    #[must_use]
    pub fn new(endpoint: String, allowed: Vec<CacheNode>, config: CurlConfig) -> Self {
        Self {
            endpoint,
            allowed,
            config,
            state: Mutex::default(),
        }
    }

    pub(crate) fn nodes(
        &self,
        http: &HttpClient,
        ring: &CacheRing,
        configured_auth: bool,
    ) -> Vec<CacheNode> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.begin_refresh(Instant::now()) {
            drop(state);
            let result = self.fetch(http, ring, configured_auth);
            state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.complete_refresh(Instant::now(), result.ok().flatten());
        }
        state.members(Instant::now(), ring).to_vec()
    }

    fn fetch(
        &self,
        http: &HttpClient,
        ring: &CacheRing,
        configured_auth: bool,
    ) -> io::Result<Option<Vec<CacheNode>>> {
        let mut request = Request::get(&self.endpoint)
            .body(())
            .map_err(io::Error::other)?;
        self.config.apply(request.headers_mut(), None)?;
        let timeout = HttpTimeout {
            connect: None,
            total: Some(Duration::from_secs(5)),
            stall: Some(Duration::from_secs(2)),
        };
        let response = http.send(request, timeout).map_err(io::Error::other)?;
        if !response.status().is_success() {
            return Ok(None);
        }
        let text = read_http_text(response.into_body().into_reader(), 16384)?;
        ring.discover(&self.allowed, configured_auth, &text)
            .map(Some)
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use super::{CacheNode, CacheRing, Snapshot};

    #[test]
    fn failed_refresh_keeps_the_last_complete_ring_until_it_expires() {
        let defaults = CacheNode::parse_list("https://a.example,https://b.example").unwrap();
        let ring = CacheRing::new(defaults, Vec::new());
        let burst = CacheNode::parse_list(
            "https://a.example,https://b.example,https://localhost:4403,https://localhost:4404,https://localhost:4405,https://localhost:4406",
        )
        .unwrap();
        let mut discovery = Snapshot::default();
        let start = Instant::now();
        assert!(discovery.begin_refresh(start));
        assert!(!discovery.begin_refresh(start));
        discovery.complete_refresh(start, Some(burst.clone()));
        assert!(!discovery.begin_refresh(start + Duration::from_secs(29)));
        let later = start + Duration::from_secs(30);
        assert!(discovery.begin_refresh(later));
        discovery.complete_refresh(later, None);
        assert!(discovery.members(later, &ring) == burst);
        let expired = start + Duration::from_secs(61);
        assert!(discovery.members(expired, &ring) == ring.permanent());
        assert!(discovery.begin_refresh(expired));
        discovery.complete_refresh(expired, Some(burst.clone()));
        assert!(discovery.members(expired, &ring) == burst);
        let next = expired + Duration::from_secs(30);
        assert!(discovery.begin_refresh(next));
        discovery.complete_refresh(next, Some(ring.permanent().to_vec()));
        assert!(discovery.members(next, &ring) == ring.permanent());
    }
}

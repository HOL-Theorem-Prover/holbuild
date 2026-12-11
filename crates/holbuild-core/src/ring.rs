use std::collections::HashSet;
use std::io;
use std::net::ToSocketAddrs;

use crate::sha256_hex;

const MEMBERS_HEADER: &str = "holbuild-cache-members-v1";

/// A cache endpoint whose literal spelling, without userinfo, determines its rank.
#[derive(Clone, PartialEq, Eq)]
pub struct CacheNode {
    identity: String,
    userinfo: Option<String>,
}

impl CacheNode {
    /// Parses the configured list in first occurrence order.
    ///
    /// # Errors
    /// An empty list or a URL without an HTTP(S) authority is rejected.
    pub fn parse_list(text: &str) -> io::Result<Vec<Self>> {
        let mut seen = HashSet::new();
        let mut nodes = Vec::new();
        for token in text
            .split(|c: char| c == ',' || c.is_ascii_whitespace())
            .filter(|token| !token.is_empty())
        {
            let node = Self::parse(token.trim_end_matches('/'))?;
            if seen.insert(node.identity.clone()) {
                nodes.push(node);
            }
        }
        if nodes.is_empty() {
            return Err(invalid("remote cache URL must not be empty"));
        }
        Ok(nodes)
    }

    fn parse(text: &str) -> io::Result<Self> {
        if text.is_empty() {
            return Err(invalid("remote cache URL must not be empty"));
        }
        let (scheme, tail) = text
            .split_once("://")
            .ok_or_else(|| invalid("invalid remote cache URL"))?;
        let (authority, path) = tail.split_at(tail.find(['/', '?', '#']).unwrap_or(tail.len()));
        let (userinfo, host) = authority
            .rsplit_once('@')
            .map_or((None, authority), |(user, host)| {
                (Some(user.to_owned()), host)
            });
        let identity = format!("{scheme}://{host}{path}");
        let url = url::Url::parse(&identity).map_err(|_| invalid("invalid remote cache URL"))?;
        if !matches!(url.scheme(), "http" | "https") || url.host().is_none() {
            return Err(invalid("invalid remote cache URL"));
        }
        Ok(Self { identity, userinfo })
    }

    #[must_use]
    pub fn identity(&self) -> &str {
        &self.identity
    }

    pub(crate) fn userinfo(&self) -> Option<&str> {
        self.userinfo.as_deref()
    }

    pub(crate) fn configured_url(&self) -> String {
        match (self.userinfo(), self.identity.split_once("://")) {
            (Some(user), Some((scheme, tail))) => format!("{scheme}://{user}@{tail}"),
            _ => self.identity.clone(),
        }
    }

    fn resolves(&self) -> bool {
        url::Url::parse(&self.identity).is_ok_and(|url| {
            url.host_str()
                .zip(url.port_or_known_default())
                .is_some_and(|(host, port)| {
                    (host.trim_matches(['[', ']']), port)
                        .to_socket_addrs()
                        .is_ok_and(|mut addresses| addresses.next().is_some())
                })
        })
    }
}

/// Configured credential recipients and the permanent fallbacks.
#[derive(Clone)]
pub struct CacheRing {
    defaults: Vec<CacheNode>,
    preferred: Vec<CacheNode>,
}

impl CacheRing {
    #[must_use]
    pub fn new(defaults: Vec<CacheNode>, preferred: Vec<CacheNode>) -> Self {
        Self {
            defaults,
            preferred,
        }
    }

    #[must_use]
    pub fn permanent(&self) -> &[CacheNode] {
        &self.defaults
    }

    /// Checks the discovery reply against the locally configured recipients.
    ///
    /// # Errors
    /// The reply must include each permanent member and use only configured identities.
    pub fn discover(
        &self,
        extra: &[CacheNode],
        has_config: bool,
        response: &str,
    ) -> io::Result<Vec<CacheNode>> {
        let mut allowed = self.defaults.clone();
        let auth = self.defaults.first().and_then(CacheNode::userinfo);
        allowed.extend(extra.iter().cloned().map(|mut node| {
            if node.userinfo.is_none() {
                node.userinfo = auth.map(str::to_owned);
            }
            node
        }));
        if has_config || allowed.iter().any(|node| node.userinfo.is_some()) {
            require_https(&allowed)?;
        }
        let mut lines = response.lines().filter(|line| !line.is_empty());
        if lines.next() != Some(MEMBERS_HEADER) {
            return Err(invalid("bad cache membership header"));
        }
        let mut selected = Vec::new();
        for line in lines {
            let node = CacheNode::parse(line)?;
            if node.userinfo.is_some() {
                return Err(invalid("cache membership contained credentials"));
            }
            let known = allowed
                .iter()
                .find(|known| known.identity == line)
                .ok_or_else(|| invalid("cache membership contained an unconfigured endpoint"))?;
            if !selected.contains(&known) {
                selected.push(known);
            }
        }
        if self.defaults.iter().any(|node| !selected.contains(&node)) {
            return Err(invalid("cache membership omitted a permanent endpoint"));
        }
        Ok(selected
            .into_iter()
            .filter(|node| self.defaults.contains(node) || node.resolves())
            .cloned()
            .collect())
    }

    #[must_use]
    pub fn ranked<'a>(&self, nodes: &'a [CacheNode], digest: &str) -> Vec<&'a CacheNode> {
        let mut ranked: Vec<_> = nodes.iter().collect();
        if ranked.len() > 1 {
            ranked.sort_by_cached_key(|node| {
                let identity = node.identity();
                let preferred = self
                    .preferred
                    .iter()
                    .any(|node| node.identity() == identity);
                let score = sha256_hex(format!("{identity}:{digest}"));
                (!preferred, std::cmp::Reverse(score), identity)
            });
        }
        ranked
    }
}

fn require_https(nodes: &[CacheNode]) -> io::Result<()> {
    for node in nodes {
        if !node
            .identity
            .get(..8)
            .is_some_and(|s| s.eq_ignore_ascii_case("https://"))
        {
            return Err(invalid(format!(
                "cache credentials must not reach plain-HTTP endpoint {}",
                node.identity
            )));
        }
    }
    Ok(())
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

#[cfg(test)]
mod tests {
    use super::{CacheNode, CacheRing, MEMBERS_HEADER};

    #[test]
    fn membership_uses_only_configured_recipients_and_credentials() {
        let defaults =
            CacheNode::parse_list("https://ci:fixture@a.example,https://ci:fixture@b.example")
                .unwrap();
        let ring = CacheRing::new(defaults, Vec::new());
        let burst = CacheNode::parse_list(
            "https://localhost:4403,https://localhost:4404,https://localhost:4405,https://localhost:4406",
        )
        .unwrap();
        let snapshot = std::iter::once(MEMBERS_HEADER)
            .chain(
                ring.permanent()
                    .iter()
                    .chain(&burst)
                    .map(CacheNode::identity),
            )
            .collect::<Vec<_>>()
            .join("\n");
        let nodes = ring.discover(&burst, false, &snapshot).unwrap();
        assert_eq!(nodes.len(), 6);
        assert!(
            nodes
                .iter()
                .all(|node| node.userinfo() == Some("ci:fixture"))
        );
        assert!(
            ring.discover(
                &burst,
                false,
                &format!("{snapshot}\nhttps://unconfigured.example")
            )
            .is_err()
        );
        assert!(
            ring.discover(
                &burst,
                false,
                &snapshot.replace("https://a.example", "https://a:reply@a.example")
            )
            .is_err()
        );
        assert!(
            ring.discover(&burst, false, &snapshot.replace("https://a.example\n", ""))
                .is_err()
        );
    }

    #[test]
    fn membership_rejects_plain_http_when_cache_auth_is_configured() {
        let address = "http://localhost:4403";
        let snapshot = format!("{MEMBERS_HEADER}\n{address}");
        let defaults = CacheNode::parse_list(address).unwrap();
        let ring = CacheRing::new(defaults, Vec::new());
        assert!(ring.discover(&[], false, &snapshot).is_ok());
        assert!(ring.discover(&[], true, &snapshot).is_err());
        let defaults = CacheNode::parse_list("http://ci:fixture@localhost:4403").unwrap();
        let authenticated = CacheRing::new(defaults, Vec::new());
        assert!(authenticated.discover(&[], false, &snapshot).is_err());
    }
}

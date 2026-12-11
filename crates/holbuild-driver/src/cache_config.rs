use std::env;
use std::num::NonZeroU64;
use std::path::PathBuf;

use anyhow::Result;
use holbuild_core::{CacheClient, CacheDiscovery, CacheNode, CacheRing, CurlConfig};
use serde::Deserialize;

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RemoteConfig {
    url: Option<String>,
    curl_config: Option<PathBuf>,
}

#[derive(Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct GcConfig {
    pub(crate) auto: bool,
    pub(crate) cache_gb: NonZeroU64,
    pub(crate) project_builds: NonZeroU64,
}

impl Default for GcConfig {
    fn default() -> Self {
        Self {
            auto: true,
            cache_gb: NonZeroU64::new(10).expect("positive cache threshold"),
            project_builds: NonZeroU64::new(1000).expect("positive build threshold"),
        }
    }
}

impl RemoteConfig {
    pub(crate) fn client(
        &self,
        override_url: Option<&str>,
        offline: bool,
    ) -> Result<Option<CacheClient>> {
        if offline {
            return Ok(None);
        }
        let env_url = nonempty_env("HOLBUILD_REMOTE_CACHE_URL");
        let Some(url) = override_url.or(env_url.as_deref()).or(self.url.as_deref()) else {
            return Ok(None);
        };
        let preferred = nonempty_env("HOLBUILD_REMOTE_CACHE_PREFERRED_URLS")
            .as_deref()
            .map(CacheNode::parse_list)
            .transpose()?
            .unwrap_or_default();
        let config_path = env::var_os("HOLBUILD_REMOTE_CACHE_CURL_CONFIG").map(PathBuf::from);
        let config = config_path
            .as_ref()
            .or(self.curl_config.as_ref())
            .map(|path| CurlConfig::read(path))
            .transpose()?;
        let ring = CacheRing::new(CacheNode::parse_list(url)?, preferred);
        Ok(Some(CacheClient::new(ring, config, discovery()?)))
    }
}

fn discovery() -> Result<Option<CacheDiscovery>> {
    let Some(endpoint) = nonempty_env("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL") else {
        return Ok(None);
    };
    let config = nonempty_env("HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG")
        .or_else(|| nonempty_env("HOLBUILD_REMOTE_EXEC_CURL_CONFIG"))
        .map(PathBuf::from)
        .map(|path| CurlConfig::read(&path))
        .transpose()?
        .unwrap_or_default();
    let allowed = nonempty_env("HOLBUILD_REMOTE_CACHE_ALLOWED_URLS")
        .as_deref()
        .map(CacheNode::parse_list)
        .transpose()?
        .unwrap_or_default();
    Ok(Some(CacheDiscovery::new(endpoint, allowed, config)))
}

fn nonempty_env(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty())
}

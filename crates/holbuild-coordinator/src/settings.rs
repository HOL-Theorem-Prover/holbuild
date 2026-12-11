use std::{env, io, time::Duration};

use holbuild_core::CacheNode;

pub(crate) struct Settings {
    pub(crate) client_token: String,
    pub(crate) worker_token: String,
    pub(crate) cache_nodes: Vec<CacheNode>,
    pub(crate) standard_tier_mb: i32,
    pub(crate) pool_size: u32,
    pub(crate) pool_timeout: Duration,
    pub(crate) events: EventSettings,
}

pub(crate) struct EventSettings {
    pub(crate) poll: Duration,
    pub(crate) burst: u32,
    pub(crate) spacing: Duration,
    pub(crate) fallback: Duration,
    pub(crate) keepalive: Duration,
}

impl Settings {
    pub(crate) fn load() -> io::Result<Self> {
        let cache_url: String = parse(
            "CACHE_URL",
            env::var("HOLBUILD_REMOTE_CACHE_URL").unwrap_or_default(),
        )?;
        let cache_nodes = if cache_url.trim().is_empty() {
            Vec::new()
        } else {
            CacheNode::parse_list(&cache_url)?
        };
        Ok(Self {
            client_token: required("CLIENT_TOKEN")?,
            worker_token: required("WORKER_TOKEN")?,
            cache_nodes,
            standard_tier_mb: parse("STANDARD_TIER_MB", 16_000)?,
            pool_size: parse("DATABASE_POOL_SIZE", 50)?,
            pool_timeout: secs("DATABASE_POOL_TIMEOUT_S", 3.0)?,
            events: EventSettings {
                poll: secs("EVENTS_POLL_SECONDS", 1.0)?,
                burst: parse("EVENTS_BURST", 3)?,
                spacing: secs("EVENTS_BURST_SPACING_SECONDS", 0.1)?,
                fallback: secs("EVENTS_FALLBACK_SECONDS", 10.0)?,
                keepalive: secs("EVENTS_KEEPALIVE_SECONDS", 15.0)?,
            },
        })
    }
}

fn required(name: &str) -> io::Result<String> {
    env::var(format!("REMOTE_EXEC_{name}"))
        .map_err(|error| io::Error::other(format!("REMOTE_EXEC_{name}: {error}")))
}

pub(crate) fn parse<T: std::str::FromStr>(name: &str, default: T) -> io::Result<T> {
    match env::var(format!("REMOTE_EXEC_{name}")) {
        Ok(value) => value
            .parse()
            .map_err(|_| io::Error::other(format!("invalid REMOTE_EXEC_{name}"))),
        Err(env::VarError::NotPresent) => Ok(default),
        Err(error) => Err(io::Error::other(format!("REMOTE_EXEC_{name}: {error}"))),
    }
}

pub(crate) fn secs(name: &str, default: f64) -> io::Result<Duration> {
    Duration::try_from_secs_f64(parse(name, default)?)
        .map_err(|_| io::Error::other(format!("invalid duration in REMOTE_EXEC_{name}")))
}

pub(crate) fn flag(name: &str, default: bool) -> io::Result<bool> {
    let value = parse(name, default.to_string())?;
    match value.to_ascii_lowercase().as_str() {
        "1" | "on" | "t" | "true" | "y" | "yes" => Ok(true),
        "0" | "off" | "f" | "false" | "n" | "no" => Ok(false),
        _ => Err(io::Error::other(format!("invalid REMOTE_EXEC_{name}"))),
    }
}

use std::collections::{BTreeSet, HashSet};
use std::env;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write as _};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Result, ensure};
use flate2::read::GzDecoder;
use holbuild_core::http_types::{Request, StatusCode};
use holbuild_core::{
    CacheClient, CacheDiscovery, CacheNode, CacheRing, ChildOutput, ChildSpec, CurlConfig,
    HttpClient, HttpTimeout, ReleaseVersion, SpecHead, Supervised, WorkerClaim,
};
use rustix::event::{PollFd, PollFlags};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;
use rustix::process::{PidfdFlags, pidfd_open};
use tar::Archive;
use tempfile::{NamedTempFile, TempDir};
use url::Url;

use super::config::Config;
use super::lifecycle::{Drain, wait};

const MIN_TOOLCHAIN_SANDBOX_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 14, 0);
const RETRIES: [u64; 9] = [1, 2, 4, 8, 15, 15, 15, 15, 15];
const ENV: &[&str] = &[
    "PATH",
    "HOME",
    "TMPDIR",
    "LANG",
    "LC_ALL",
    "CURL_CA_BUNDLE",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "HOL4_Z3_EXECUTABLE",
    "HOL4_CVC_EXECUTABLE",
    "HOL4_CSDP_EXECUTABLE",
    "HOL4_EPROVER_EXECUTABLE",
    "HOL4_VAMPIRE_EXECUTABLE",
    "HOL4_ZIPPERPOSITION_EXECUTABLE",
    "HOL4_JAVA_EXECUTABLE",
    "HOL4_KODKODI",
    "MINISAT_HOME",
];
const PROXY: &[&str] = &["http_proxy", "https_proxy", "all_proxy", "no_proxy"];

pub(super) struct Releases {
    baked: PathBuf,
    root: PathBuf,
    source: String,
    minimum: ReleaseVersion,
    cache: CacheClient,
    downloads: HttpClient,
    checked: HashSet<PathBuf>,
    discovery: Option<NamedTempFile>,
}

pub(super) struct Spec {
    pub(super) head: SpecHead,
    pub(super) text: String,
}

#[derive(Debug)]
pub(super) enum PreparationError {
    Drain,
    Unreleased(String),
    Unavailable(String),
    Internal(anyhow::Error),
}

impl From<anyhow::Error> for PreparationError {
    fn from(error: anyhow::Error) -> Self {
        Self::Internal(error)
    }
}

impl Releases {
    pub(super) fn new(
        config: &Config,
        cache_http: HttpClient,
        downloads: HttpClient,
    ) -> Result<Self> {
        let nodes = CacheNode::parse_list(&config.remote_cache)?;
        let preferred = env::var("HOLBUILD_REMOTE_CACHE_PREFERRED_URLS")
            .ok()
            .filter(|value| !value.trim().is_empty())
            .map(|value| CacheNode::parse_list(&value))
            .transpose()?
            .unwrap_or_default();
        let curl = env::var_os("HOLBUILD_REMOTE_CACHE_CURL_CONFIG")
            .filter(|path| !path.is_empty())
            .map(|path| CurlConfig::read(Path::new(&path)))
            .transpose()?;
        let (discovery, auth) = discovery(config)?;
        let cache = CacheClient::new(CacheRing::new(nodes, preferred), curl, discovery)
            .with_transport(cache_http);
        Ok(Self {
            baked: config.baked.clone(),
            root: config.releases.clone(),
            source: config.source_url.clone(),
            minimum: config.minimum,
            cache,
            downloads,
            checked: HashSet::new(),
            discovery: auth,
        })
    }

    pub(super) fn spec(
        &self,
        claim: &WorkerClaim,
        drain: &Drain,
    ) -> Result<Spec, PreparationError> {
        let text = if let Some(inline) = claim
            .inline
            .iter()
            .find(|blob| blob.sha256() == claim.spec_sha256)
        {
            String::from_utf8(inline.bytes().to_vec()).map_err(anyhow::Error::from)?
        } else {
            self.fetch_spec(&claim.spec_sha256, drain)?
        };
        let head = SpecHead::parse(&text).map_err(PreparationError::Unreleased)?;
        Ok(Spec { head, text })
    }

    pub(super) fn urls(&self) -> String {
        self.cache.active_urls()
    }

    fn fetch_spec(&self, digest: &str, drain: &Drain) -> Result<String, PreparationError> {
        let delays = retry_delays();
        let deadline = Instant::now() + delays.iter().sum::<Duration>();
        let mut delays = delays.into_iter();
        loop {
            let response = self.cache.fetch_spec(digest);
            if drain.stopping() {
                return Err(PreparationError::Drain);
            }
            match response {
                Ok(Some(text)) => return Ok(text),
                Ok(None) => {
                    return Err(PreparationError::Internal(anyhow::anyhow!(
                        "spec {digest} is missing from the remote cache: HTTP 404"
                    )));
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    let delay = delays.next().filter(|delay| {
                        !self.urls().contains(',') && Instant::now() + *delay <= deadline
                    });
                    let Some(delay) = delay else {
                        return Err(PreparationError::Unavailable(error.to_string()));
                    };
                    eprintln!("{error}; retrying in {} s", delay.as_secs_f64());
                    drain.pause(delay);
                }
                Err(error) => return Err(PreparationError::Internal(error.into())),
            }
        }
    }

    pub(super) fn holbuild(
        &mut self,
        version: ReleaseVersion,
        drain: &Drain,
    ) -> Result<PathBuf, PreparationError> {
        if version < self.minimum {
            return Err(PreparationError::Unreleased(format!(
                "holbuild {version} is older than this worker's minimum release {}",
                self.minimum
            )));
        }
        let name = format!("v{version}");
        let baked = binary(&self.baked.join(&name));
        let path = if executable(&baked) {
            baked
        } else {
            self.install(version, &name, drain)?
        };
        if !self.checked.contains(&path) {
            let child = Supervised::spawn_isolated(
                &command(
                    path.clone(),
                    ["sandbox-check".into()],
                    PathBuf::from("."),
                    action_env(version, None),
                ),
                None,
            )
            .map_err(anyhow::Error::from)?;
            wait_child(child, drain, Duration::from_secs(30))?;
            self.checked.insert(path.clone());
        }
        Ok(path)
    }

    fn install(
        &self,
        version: ReleaseVersion,
        name: &str,
        drain: &Drain,
    ) -> Result<PathBuf, PreparationError> {
        let directory = self.root.join(name);
        if !directory.join(".complete").exists() {
            fs::create_dir_all(&self.root).map_err(anyhow::Error::from)?;
            let lock = self.lock(name, drain)?;
            if !directory.join(".complete").exists() {
                self.build(version, &directory, drain)?;
            }
            drop(lock);
        }
        Ok(binary(&directory))
    }

    fn lock(&self, version: &str, drain: &Drain) -> Result<File, PreparationError> {
        let lock = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.root.join(format!("{version}.lock")))
            .map_err(anyhow::Error::from)?;
        loop {
            if drain.stopping() {
                return Err(PreparationError::Drain);
            }
            match flock(&lock, FlockOperation::NonBlockingLockExclusive) {
                Ok(()) => return Ok(lock),
                Err(Errno::WOULDBLOCK) => drain.pause(Duration::from_millis(100)),
                Err(error) => return Err(PreparationError::Internal(error.into())),
            }
        }
    }

    fn build(
        &self,
        version: ReleaseVersion,
        destination: &Path,
        drain: &Drain,
    ) -> Result<(), PreparationError> {
        let source = self.source.replace("{version}", &version.to_string());
        eprintln!("building holbuild {version} from its source archive");
        let archive = self.open_archive(&source, version, drain)?;
        let stage = TempDir::new_in(&self.root).map_err(anyhow::Error::from)?;
        let tree = unpack(archive, stage.path(), drain)?;
        match fs::remove_dir_all(destination) {
            Ok(()) => (),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(PreparationError::Internal(error.into())),
        }
        fs::rename(tree, destination).map_err(anyhow::Error::from)?;
        let make = command(
            PathBuf::from("make"),
            ["bin/holbuild".into()],
            destination.into(),
            build_env(),
        );
        let child = Supervised::spawn_isolated(&make, None).map_err(anyhow::Error::from)?;
        wait_child(child, drain, Duration::from_hours(1))?;
        File::create(destination.join(".complete")).map_err(anyhow::Error::from)?;
        Ok(())
    }

    fn open_archive(
        &self,
        source: &str,
        version: ReleaseVersion,
        drain: &Drain,
    ) -> Result<Box<dyn io::Read>, PreparationError> {
        let url = Url::parse(source).map_err(anyhow::Error::from)?;
        if url.scheme() == "file" {
            let path = url
                .to_file_path()
                .map_err(|()| anyhow::anyhow!("invalid release file URL"))?;
            return match File::open(path) {
                Ok(file) => Ok(Box::new(file)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Err(missing(version)),
                Err(error) => Err(PreparationError::Internal(error.into())),
            };
        }
        let request = Request::get(url.as_str())
            .body(())
            .map_err(anyhow::Error::from)?;
        let reply = self.downloads.send(
            request,
            HttpTimeout {
                total: Some(Duration::from_secs(300)),
                stall: Some(Duration::from_secs(30)),
                connect: None,
            },
        );
        if drain.stopping() {
            return Err(PreparationError::Drain);
        }
        let reply = reply.map_err(anyhow::Error::from)?;
        match reply.status() {
            StatusCode::NOT_FOUND => Err(missing(version)),
            status if status.is_success() => Ok(Box::new(reply.into_body().into_reader())),
            status => Err(PreparationError::Internal(anyhow::anyhow!(
                "release download answered {status}"
            ))),
        }
    }

    pub(super) fn newest(&self, floor: ReleaseVersion) -> Option<(ReleaseVersion, PathBuf)> {
        [&self.baked, &self.root]
            .into_iter()
            .enumerate()
            .flat_map(|(index, root)| {
                fs::read_dir(root)
                    .into_iter()
                    .flatten()
                    .filter_map(move |entry| {
                        let entry = entry.ok()?;
                        let version: ReleaseVersion = entry
                            .file_name()
                            .to_str()?
                            .strip_prefix('v')?
                            .parse()
                            .ok()?;
                        let path = binary(&entry.path());
                        (version >= floor
                            && executable(&path)
                            && (index == 0 || entry.path().join(".complete").exists()))
                        .then_some((version, path))
                    })
            })
            .reduce(|first, second| if first.0 >= second.0 { first } else { second })
    }

    pub(super) fn environment(&self, version: ReleaseVersion) -> Vec<(OsString, OsString)> {
        action_env(version, self.discovery.as_ref().map(NamedTempFile::path))
    }
}

fn unpack(
    input: impl io::Read,
    destination: &Path,
    drain: &Drain,
) -> Result<PathBuf, PreparationError> {
    let mut archive = Archive::new(GzDecoder::new(input));
    let mut roots = BTreeSet::new();
    for file in archive.entries().map_err(anyhow::Error::from)? {
        if drain.stopping() {
            return Err(PreparationError::Drain);
        }
        let mut file = file.map_err(anyhow::Error::from)?;
        let kind = file.header().entry_type();
        if kind.is_pax_global_extensions() {
            continue;
        }
        let path = file.path().map_err(anyhow::Error::from)?;
        let mut components = path.components();
        let Some(Component::Normal(root)) = components.next() else {
            return Err(anyhow::anyhow!("invalid release archive path").into());
        };
        if !components.all(|part| matches!(part, Component::Normal(_))) {
            return Err(anyhow::anyhow!("invalid release archive path").into());
        }
        roots.insert(root.to_owned());
        if !(kind.is_dir() || kind.is_file()) {
            return Err(anyhow::anyhow!("unsupported release archive entry: {kind:?}").into());
        }
        if !file.unpack_in(destination).map_err(anyhow::Error::from)? {
            return Err(
                anyhow::anyhow!("release archive entry escapes the staging directory").into(),
            );
        }
    }
    if roots.len() != 1 {
        return Err(
            anyhow::anyhow!("expected one top-level directory in a release archive").into(),
        );
    }
    Ok(destination.join(roots.pop_first().expect("one archive root")))
}

fn missing(version: ReleaseVersion) -> PreparationError {
    PreparationError::Unreleased(format!("holbuild {version} has no source release"))
}

fn binary(directory: &Path) -> PathBuf {
    directory.join("bin/holbuild")
}

fn executable(binary: &Path) -> bool {
    binary
        .metadata()
        .is_ok_and(|info| info.is_file() && info.permissions().mode() & 0o111 != 0)
}

pub(super) fn command(
    program: PathBuf,
    args: impl IntoIterator<Item = OsString>,
    dir: PathBuf,
    env: Vec<(OsString, OsString)>,
) -> ChildSpec {
    ChildSpec {
        program: program.into(),
        args: args.into_iter().collect(),
        dir,
        env,
        output: ChildOutput::Inherit,
        oom_score: None,
        mutation_lease: None,
    }
}

pub(super) fn wait_child(
    child: Supervised,
    drain: &Drain,
    maximum: Duration,
) -> Result<(), PreparationError> {
    let cancel = child.canceller();
    let pid = pidfd_open(child.pid(), PidfdFlags::empty());
    let outcome = match pid {
        Ok(pid) => {
            let mut fds = [PollFd::new(&pid, PollFlags::IN), drain.poll_fd()];
            wait(&mut fds, maximum).map(|()| fds[0].revents().contains(PollFlags::IN))
        }
        Err(error) => Err(error.into()),
    };
    if !matches!(outcome, Ok(true)) {
        cancel.cancel();
    }
    let finished = child.wait().map_err(anyhow::Error::from)?;
    if drain.stopping() {
        return Err(PreparationError::Drain);
    }
    if !outcome.map_err(anyhow::Error::from)? {
        return Err(anyhow::anyhow!("release command timed out").into());
    }
    if finished.code != 0 {
        return Err(anyhow::anyhow!("release command exited with code {}", finished.code).into());
    }
    Ok(())
}

fn retry_delays() -> Vec<Duration> {
    let configured = env::var("HOLBUILD_TEST_CACHE_RETRY_DELAYS")
        .ok()
        .and_then(|value| {
            value
                .split(',')
                .map(|text| Duration::try_from_secs_f64(text.parse().ok()?).ok())
                .collect()
        });
    configured.unwrap_or_else(|| RETRIES.into_iter().map(Duration::from_secs).collect())
}

fn action_env(version: ReleaseVersion, discovery: Option<&Path>) -> Vec<(OsString, OsString)> {
    const TRUSTED: &str = "HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES";
    let mut vars: Vec<_> = env::vars_os()
        .filter(|(name, _)| {
            let Some(name) = name.to_str() else {
                return false;
            };
            !name.starts_with("HOLBUILD_REMOTE_EXEC_")
                && !matches!(
                    name,
                    "HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN"
                        | "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG"
                )
                && (name.starts_with("HOLBUILD_")
                    || ENV.contains(&name)
                    || PROXY.contains(&name.to_ascii_lowercase().as_str()))
        })
        .collect();
    if let Some(discovery) = discovery {
        vars.push((
            "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG".into(),
            discovery.as_os_str().into(),
        ));
    }
    if version < MIN_TOOLCHAIN_SANDBOX_RELEASE {
        let tight = env::var(TRUSTED).ok().map(|value| {
            value
                .split_ascii_whitespace()
                .filter(|part| *part != "*")
                .collect::<Vec<_>>()
                .join(" ")
        });
        vars.retain(|(name, _)| name != TRUSTED);
        if let Some(tight) = tight.filter(|text| !text.is_empty()) {
            vars.push((TRUSTED.into(), tight.into()));
        }
    }
    vars
}

fn build_env() -> Vec<(OsString, OsString)> {
    env::vars_os()
        .filter(|(name, _)| {
            name != "REMOTE_EXEC_WORKER_TOKEN"
                && !name
                    .as_encoded_bytes()
                    .starts_with(b"HOLBUILD_REMOTE_EXEC_")
        })
        .collect()
}

fn discovery(config: &Config) -> Result<(Option<CacheDiscovery>, Option<NamedTempFile>)> {
    use hmac::{Hmac, KeyInit, Mac as _};
    let Ok(url) = env::var("HOLBUILD_REMOTE_CACHE_DISCOVERY_URL") else {
        return Ok((None, None));
    };
    ensure!(
        url == format!("{}/v1/cache/members", config.coordinator),
        "cache discovery must use this worker's coordinator /v1/cache/members endpoint"
    );
    let nodes = CacheNode::parse_list(
        &env::var("HOLBUILD_REMOTE_CACHE_ALLOWED_URLS")
            .unwrap_or_else(|_| config.remote_cache.clone()),
    )?;
    let mut mac = Hmac::<sha2::Sha256>::new_from_slice(config.token.as_bytes())
        .expect("HMAC accepts any key size");
    mac.update(b"holbuild-cache-members-v1");
    let bearer = hex::encode(mac.finalize().into_bytes());
    let mut auth = NamedTempFile::new()?;
    writeln!(auth, "header = \"Authorization: Bearer {bearer}\"")?;
    let curl = CurlConfig::read(auth.path())?;
    Ok((Some(CacheDiscovery::new(url, nodes, curl)), Some(auth)))
}

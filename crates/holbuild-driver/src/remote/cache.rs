use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use holbuild_core::http_types::{Request, Response, StatusCode};
use holbuild_core::{
    HttpBody, HttpClient, HttpSendBody, HttpTimeout, file_sha256, read_http_text,
    remote_action_key, sha256_hex,
};

use super::endpoint::Endpoint;

const HEADER: &str = "holbuild-remote-cache-action-v2";
const TEXT_MARKER: &str = "manifest-text-v1\n";
const MAX_RECORD: u64 = 8 * 1024 * 1024;

pub(crate) struct CacheClient {
    service: Endpoint,
    http: HttpClient,
}

#[derive(Clone, Copy)]
pub(crate) struct CacheRead {
    pub(crate) required: bool,
    pub(crate) revalidate: bool,
}

impl CacheClient {
    pub(super) fn new(url: &str) -> Result<Self> {
        let service = Endpoint::new(url, "remote cache", "HOLBUILD_REMOTE_CACHE_CURL_CONFIG")?;
        Ok(Self {
            service,
            http: HttpClient::new(),
        })
    }

    pub(crate) fn get_action(
        &self,
        key: &str,
        policy: CacheRead,
        accept: impl Fn(&RemoteAction) -> bool,
    ) -> Result<Option<RemoteAction>> {
        let url = self.service.route(&["ac", &remote_action_key(key)]);
        let mut request = Request::get(url.as_str());
        if policy.revalidate {
            request = request.header("Cache-Control", "no-cache");
        }
        let reply = self.send(request.body(())?);
        let response = match reply {
            Err(_) if !policy.required => return Ok(None),
            other => other?,
        };
        if !found(response.status(), policy.required)? {
            return Ok(None);
        }
        let text = read_http_text(response.into_body().into_reader(), MAX_RECORD)?;
        let action = RemoteAction::parse(&text)?;
        Ok(accept(&action).then_some(action))
    }

    pub(crate) fn head_blob(&self, digest: &str, policy: CacheRead) -> Result<bool> {
        require_digest(digest)?;
        let url = self.service.route(&["cas", digest]);
        let mut request = Request::head(url.as_str());
        if policy.revalidate {
            request = request.header("Cache-Control", "no-cache");
        }
        found(self.send(request.body(())?)?.status(), policy.required)
    }

    pub(crate) fn fetch_blob(&self, digest: &str, size: Option<u64>, path: &Path) -> Result<bool> {
        require_digest(digest)?;
        let url = self.service.route(&["cas", digest]);
        let response = self.send(Request::get(url.as_str()).body(())?)?;
        if !found(response.status(), true)? {
            return Ok(false);
        }
        let dir = path
            .parent()
            .filter(|dir| !dir.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        fs::create_dir_all(dir)?;
        let mut stage = tempfile::NamedTempFile::new_in(dir)?;
        let mut reader = response.into_body().into_reader();
        let actual = if let Some(size) = size {
            io::copy(&mut reader.take(size.saturating_add(1)), &mut stage)?
        } else {
            io::copy(&mut reader, &mut stage)?
        };
        if size.is_some_and(|size| actual != size) || file_sha256(stage.path())? != digest {
            bail!("downloaded blob has the wrong size or digest: {digest}");
        }
        stage.persist(path)?;
        Ok(true)
    }

    pub(crate) fn put_blob(&self, digest: &str, path: &Path) -> Result<bool> {
        require_digest(digest)?;
        if file_sha256(path)? != digest {
            bail!("blob SHA256 mismatch: expected {digest}");
        }
        let url = self.service.route(&["cas", digest]);
        let file = File::open(path)?;
        let response = self.send(
            Request::put(url.as_str())
                .header("Content-Length", file.metadata()?.len())
                .body(file)?,
        )?;
        Ok(response.status().is_success())
    }

    pub(crate) fn put_action(&self, key: &str, action: &RemoteAction) -> Result<bool> {
        let url = self.service.route(&["ac", &remote_action_key(key)]);
        let text = action.render();
        let response = self.send(Request::put(url.as_str()).body(text.as_bytes())?)?;
        Ok(response.status().is_success())
    }

    fn send<T: HttpSendBody>(&self, request: Request<T>) -> Result<Response<HttpBody>> {
        self.service.send(
            &self.http,
            request,
            HttpTimeout {
                total: Some(Duration::from_mins(30)),
                stall: Some(Duration::from_secs(30)),
            },
        )
    }
}

fn found(status: StatusCode, required: bool) -> Result<bool> {
    if status == StatusCode::NOT_FOUND || (!required && status.is_server_error()) {
        return Ok(false);
    }
    if !status.is_success() {
        bail!("remote cache answered HTTP {}", status.as_u16());
    }
    Ok(true)
}

pub(crate) struct CacheBlob {
    digest: String,
    size: u64,
}

impl CacheBlob {
    pub(crate) fn new(digest: String, size: u64) -> Result<Self> {
        require_digest(&digest)?;
        Ok(Self { digest, size })
    }

    pub(crate) fn digest(&self) -> &str {
        &self.digest
    }

    pub(crate) fn size(&self) -> u64 {
        self.size
    }
}

pub(crate) struct RemoteAction {
    pub(crate) manifest: String,
    pub(crate) blobs: Vec<CacheBlob>,
}

impl RemoteAction {
    fn parse(text: &str) -> Result<Self> {
        let (head, manifest) = text
            .split_once(TEXT_MARKER)
            .context("remote action metadata missing manifest marker")?;
        let mut lines = head.lines();
        if lines.next() != Some(HEADER) {
            bail!("remote action metadata has unsupported header");
        }
        let mut digest = None;
        let mut length = None;
        let mut blobs = Vec::new();
        for line in lines {
            let words: Vec<_> = line.split_ascii_whitespace().collect();
            match words.as_slice() {
                ["manifest-sha256", hash] => digest = Some(*hash),
                ["manifest-size", bytes] => length = Some(bytes.parse::<usize>()?),
                ["blob", hash, size] => {
                    blobs.push(CacheBlob::new((*hash).to_owned(), size.parse()?)?);
                }
                _ => {}
            }
        }
        if digest != Some(sha256_hex(manifest).as_str()) || length != Some(manifest.len()) {
            bail!("remote action metadata does not match the manifest");
        }
        Ok(Self {
            manifest: manifest.to_owned(),
            blobs,
        })
    }

    fn render(&self) -> String {
        let hash = sha256_hex(&self.manifest);
        let size = self.manifest.len();
        let mut text = format!("{HEADER}\nmanifest-sha256 {hash}\nmanifest-size {size}\n");
        for blob in &self.blobs {
            writeln!(text, "blob {} {}", blob.digest, blob.size).expect("writes to String succeed");
        }
        text.push_str(TEXT_MARKER);
        text.push_str(&self.manifest);
        text
    }
}

fn require_digest(digest: &str) -> Result<()> {
    if digest.len() != 64
        || !digest
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        bail!("invalid cache blob SHA256");
    }
    Ok(())
}

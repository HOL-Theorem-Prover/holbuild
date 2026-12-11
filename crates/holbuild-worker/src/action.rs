use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{ChildSpec, ReleaseVersion, WorkerClaim, sha256_hex};

use super::config::{ActionConfig, MIN_CONE_RECORD_RELEASE, Sharing};
use super::releases::{Releases, Spec, command};

const MIN_FREE_FLOOR_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 14, 57);
const MIN_PIPELINE_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 14, 75);
const MIN_SHARE_DEPS_HEAP_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 14, 99);
const MIN_SPEC_FILE_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 27);
const MIN_LAST_HOST_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 32);
const MIN_CHECKOUT_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 34);
const MIN_ANSWER_BEFORE_UPLOAD_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 41);
const MIN_INLINE_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 55);

pub(super) struct Invocation<'a> {
    pub(super) action: &'a ActionConfig,
    pub(super) claim: &'a WorkerClaim,
    pub(super) releases: &'a Releases,
    pub(super) spec: &'a Spec,
    pub(super) cone_records: bool,
}

impl Invocation<'_> {
    pub(super) fn command(&self, executable: PathBuf, scratch: &Path) -> Result<ChildSpec> {
        let version = self.spec.head.version;
        let mut args = vec![
            "--remote-cache".into(),
            self.releases.urls().into(),
            "--max-heap".into(),
            self.heap().to_string().into(),
        ];
        if let Some(directory) = &self.action.cooperate {
            args.extend(["--cooperate-dir".into(), directory.as_os_str().to_owned()]);
        }
        args.extend([
            "exec-action".into(),
            self.claim.spec_sha256.clone().into(),
            "--cache-limit-gb".into(),
            self.action.cache_limit.to_string().into(),
            "--result".into(),
            scratch.join("result").into(),
        ]);
        if version >= MIN_FREE_FLOOR_RELEASE {
            args.extend([
                "--cache-min-free-gb".into(),
                self.action.min_free.to_string().into(),
            ]);
        }
        if version >= MIN_SPEC_FILE_RELEASE && sha256_hex(&self.spec.text) == self.claim.spec_sha256
        {
            let path = scratch.join("spec");
            fs::write(&path, &self.spec.text)?;
            args.extend(["--spec-file".into(), path.into()]);
        }
        self.flags(&mut args);
        self.ahead(&mut args);
        if version >= MIN_INLINE_RELEASE {
            self.inline(scratch, &mut args);
            args.push("--inline-log".into());
        }
        Ok(command(
            executable,
            args,
            PathBuf::from("."),
            self.releases.environment(version),
        ))
    }

    pub(super) fn heap(&self) -> u64 {
        self.claim.max_heap_mb.unwrap_or(self.action.max_heap)
    }

    fn flags(&self, args: &mut Vec<OsString>) {
        let version = self.spec.head.version;
        let flags = [
            (self.action.sharing == Sharing::Heaps, "--share-heaps"),
            (
                self.action.sharing == Sharing::Dependencies
                    && version >= MIN_SHARE_DEPS_HEAP_RELEASE,
                "--share-deps-heap",
            ),
            (
                self.claim.pipeline && version >= MIN_PIPELINE_RELEASE,
                "--pipeline",
            ),
            (
                self.claim.last_host && version >= MIN_LAST_HOST_RELEASE,
                "--last-host",
            ),
            (
                !self.action.upload_before_result && version >= MIN_ANSWER_BEFORE_UPLOAD_RELEASE,
                "--answer-before-upload",
            ),
            (
                self.cone_records && version >= MIN_CONE_RECORD_RELEASE,
                "--cone-records",
            ),
        ];
        args.extend(
            flags
                .into_iter()
                .filter(|(enable, _)| *enable)
                .map(|(_, flag)| OsString::from(flag)),
        );
        if version >= MIN_CHECKOUT_RELEASE
            && let Some(checkout) = &self.claim.checkout
        {
            args.extend(["--checkout".into(), checkout.into()]);
        }
    }

    fn ahead(&self, args: &mut Vec<OsString>) {
        for parent in &self.claim.ahead_parents {
            args.extend([
                "--ahead-parent".into(),
                format!("{}:{}", parent.input_key, parent.spec_sha256).into(),
            ]);
        }
        if !self.claim.ahead_parents.is_empty()
            && let Some(seconds) = self.action.ahead_wait
        {
            args.extend(["--ahead-wait-seconds".into(), seconds.to_string().into()]);
        }
    }

    fn inline(&self, scratch: &Path, args: &mut Vec<OsString>) {
        let start = args.len();
        for blob in self
            .claim
            .inline
            .iter()
            .filter(|blob| blob.sha256() != self.claim.spec_sha256)
        {
            let path = scratch.join(format!("blob-{}", blob.sha256()));
            if let Err(error) = fs::write(&path, blob.bytes()) {
                eprintln!("exec-action will fetch inline files from the remote cache: {error}");
                args.truncate(start);
                break;
            }
            args.extend(["--blob-file".into(), path.into()]);
        }
    }
}

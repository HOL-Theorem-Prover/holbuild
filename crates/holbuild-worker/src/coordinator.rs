use std::io;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use holbuild_core::http_types::{Method, Request, Response, StatusCode};
use holbuild_core::{
    ActionResult, HttpBody, HttpClient, HttpTimeout, WorkerClaim, WorkerClaimRequest,
    WorkerHeartbeat, WorkerIdentity, WorkerKind, WorkerPhases, WorkerPublished, WorkerReport,
    WorkerTier, read_http_text,
};
use serde::Serialize;

use super::config::Config;
use super::lifecycle::Drain;
use super::telemetry::Host;

const REQUEST: Duration = Duration::from_secs(15);
const DRAIN_REPORT: Duration = Duration::from_secs(2);
const BODY_LIMIT: u64 = 2 * 1024 * 1024;

pub(super) enum ClaimReply {
    Action(Box<WorkerClaim>),
    Empty { spilled: bool },
}

pub(super) struct Coordinator {
    url: String,
    token: String,
    claim_http: HttpClient,
    http: HttpClient,
    host: Host,
    identity: WorkerIdentity,
    wait: Duration,
    ahead: bool,
}

impl Coordinator {
    pub(super) fn new(config: &Config, host: Host, claim_http: HttpClient) -> Self {
        let tiers = config
            .tiers
            .iter()
            .map(|name| match name.as_str() {
                "high" => WorkerTier::High,
                _ => WorkerTier::Standard,
            })
            .collect::<Vec<_>>();
        let kind = if config.checks_only {
            WorkerKind::Check
        } else {
            WorkerKind::Ordinary
        };
        Self {
            url: config.coordinator.clone(),
            token: config.token.clone(),
            claim_http,
            http: HttpClient::with_idle_connections(3),
            host,
            identity: WorkerIdentity {
                tier: tiers[0],
                also_claim: tiers[1..].to_vec(),
                worker: config.name.clone(),
                kind,
                host: None,
                host_workers: config.host_workers,
            },
            wait: config.claim_wait,
            ahead: config.action.load_ahead,
        }
    }

    fn identity(&self) -> WorkerIdentity {
        WorkerIdentity {
            host: self.host.report(),
            ..self.identity.clone()
        }
    }

    pub(super) fn claim(&self, phases: &mut WorkerPhases) -> Result<ClaimReply> {
        let body = WorkerClaimRequest {
            identity: self.identity(),
            wait_s: self.wait.as_secs_f64(),
            phases: Some(*phases),
            ahead: self.ahead,
        };
        let request = self.json("/v1/work/claim", &body)?;
        let started = Instant::now();
        let reply = self.claim_http.send_with_body_limit(
            request,
            deadline(Duration::from_secs(30) + self.wait),
            Duration::from_secs(5),
        );
        if reply.is_ok() {
            *phases = WorkerPhases::default();
        }
        phases.claim += started.elapsed().as_secs_f64();
        let reply = reply?;
        let spilled = reply
            .headers()
            .get("Holbuild-Spilled")
            .is_some_and(|header| header == "1");
        let body = BodyReply::read(reply)?;
        match body.status {
            StatusCode::NO_CONTENT => Ok(ClaimReply::Empty { spilled }),
            StatusCode::OK => Ok(ClaimReply::Action(serde_json::from_str(&body.text)?)),
            _ => Err(body.error("claim")),
        }
    }

    pub(super) fn report(&self, drain: &Drain, idle: bool) {
        let body = WorkerReport {
            identity: self.identity(),
            draining: drain.stopping(),
            idle,
        };
        let timeout = if body.draining { DRAIN_REPORT } else { REQUEST };
        self.notice("/v1/work/report", &body, timeout, "host report");
    }

    pub(super) fn heartbeat(&self, token: &str, draining: bool) -> Result<bool> {
        let body = WorkerHeartbeat {
            host: self.host.report(),
            draining,
        };
        let reply = self.post(&path(token, "heartbeat"), &body, REQUEST)?;
        match reply.status {
            StatusCode::OK => Ok(true),
            StatusCode::CONFLICT => Ok(false),
            _ => Err(reply.error("heartbeat")),
        }
    }

    pub(super) fn outlined(&self, token: &str) {
        self.notice(
            &path(token, "outlined"),
            &WorkerHeartbeat {
                host: self.host.report(),
                draining: false,
            },
            REQUEST,
            "outline report",
        );
    }

    pub(super) fn published(&self, token: &str, ok: bool) {
        self.notice(
            &path(token, "published"),
            &WorkerPublished { ok },
            REQUEST,
            "upload report",
        );
    }

    fn notice(&self, path: &str, body: &impl Serialize, timeout: Duration, name: &str) {
        let result = self
            .post(path, body, timeout)
            .and_then(|reply| match reply.status {
                StatusCode::NO_CONTENT | StatusCode::NOT_FOUND => Ok(()),
                _ => Err(reply.error(name)),
            });
        if let Err(error) = result {
            eprintln!("{name}: {error}");
        }
    }

    pub(super) fn complete(&self, completion: &mut Completion<'_>, drain: &Drain) -> Result<()> {
        let path = path(completion.token, "complete");
        let deadline = Instant::now()
            .checked_add(completion.lease)
            .unwrap_or_else(Instant::now);
        let mut delay = Duration::from_secs(1);
        loop {
            let time_left = completion.remaining(deadline, drain);
            let request = self.request(&path, "text/plain", completion.payload())?;
            let reply = self.send(
                request,
                time_left.min(REQUEST).max(Duration::from_millis(100)),
            );
            let failure = match reply {
                Ok(reply) if reply.status == StatusCode::OK => return Ok(()),
                Ok(reply) if reply.status == StatusCode::CONFLICT => {
                    eprintln!("result dropped as stale: {}", reply.text);
                    return Ok(());
                }
                Ok(reply) if !reply.status.is_server_error() => return Err(reply.error("complete")),
                Ok(reply) => reply.error("complete"),
                Err(error) => error,
            };
            if delay > completion.remaining(deadline, drain) {
                return Err(failure);
            }
            eprintln!("{failure}; retrying in {} s", delay.as_secs());
            if drain.stopping() {
                std::thread::sleep(delay);
            } else {
                drain.pause(delay);
            }
            delay = (delay * 2).min(Duration::from_secs(8));
        }
    }

    fn post(&self, path: &str, body: &impl Serialize, timeout: Duration) -> Result<BodyReply> {
        self.send(self.json(path, body)?, timeout)
    }

    fn send(&self, request: Request<Vec<u8>>, timeout: Duration) -> Result<BodyReply> {
        let reply = self.http.send_with_body_limit(
            request,
            deadline(timeout),
            timeout.min(Duration::from_secs(5)),
        )?;
        BodyReply::read(reply)
    }

    fn json(&self, path: &str, body: &impl Serialize) -> Result<Request<Vec<u8>>> {
        self.request(path, "application/json", serde_json::to_vec(body)?)
    }

    fn request(&self, path: &str, content_type: &str, body: Vec<u8>) -> Result<Request<Vec<u8>>> {
        if path.contains(['\n', '\r']) {
            bail!("invalid worker request path");
        }
        Ok(Request::builder()
            .method(Method::POST)
            .uri(format!("{}{path}", self.url))
            .header("Authorization", format!("Bearer {}", self.token))
            .header("Content-Type", content_type)
            .body(body)?)
    }
}

fn path(token: &str, operation: &str) -> String {
    format!("/v1/work/{token}/{operation}")
}

fn deadline(total: Duration) -> HttpTimeout {
    HttpTimeout {
        total: Some(total),
        ..HttpTimeout::default()
    }
}

struct BodyReply {
    status: StatusCode,
    text: String,
}

impl BodyReply {
    fn read(reply: Response<HttpBody>) -> Result<Self> {
        Ok(Self {
            status: reply.status(),
            text: read_http_text(reply.into_body().into_reader(), BODY_LIMIT)?,
        })
    }

    fn error(self, operation: &str) -> anyhow::Error {
        io::Error::other(format!(
            "{operation} answered {}: {}",
            self.status, self.text
        ))
        .into()
    }
}

pub(super) struct Completion<'a> {
    pub(super) record: ActionResult,
    pub(super) token: &'a str,
    pub(super) lease: Duration,
    pub(super) sampled: Option<Instant>,
    pub(super) publication_grace: Duration,
}

impl Completion<'_> {
    fn payload(&mut self) -> Vec<u8> {
        if let (Some(at), Some(memory)) = (self.sampled, &mut self.record.start_memory) {
            memory.age_secs = at.elapsed().as_secs_f64();
        }
        self.record.to_string().into_bytes()
    }

    fn remaining(&self, deadline: Instant, drain: &Drain) -> Duration {
        let deadline = drain.deadline().map_or(deadline, |stop| {
            deadline.min(stop + self.publication_grace + Duration::from_secs(7))
        });
        deadline.saturating_duration_since(Instant::now())
    }
}

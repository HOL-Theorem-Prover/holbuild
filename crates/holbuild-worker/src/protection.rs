use std::env;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use holbuild_core::http_types::Request;
use holbuild_core::{ChildOutput, ChildSpec, HttpClient, HttpTimeout, Supervised, read_http_text};
use serde::{Deserialize, Serialize};

use super::config::Config;

const WINDOW: Duration = Duration::from_mins(180);

pub(super) struct Protection(Mutex<ProtectionState>);

struct ProtectionState {
    backend: Option<Backend>,
    status: Status,
    since: Option<Instant>,
    until: Option<Instant>,
    blocked: bool,
}

enum Backend {
    Command(Vec<String>),
    Ecs { url: String, http: HttpClient },
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    Off,
    On,
    Unknown,
}

impl Protection {
    pub(super) fn new(config: &Config) -> Self {
        let backend = if config.checks_only {
            None
        } else if let Some(command) = &config.protection {
            Some(Backend::Command(command.clone()))
        } else {
            env::var("ECS_AGENT_URI").ok().map(|url| Backend::Ecs {
                url: format!("{}/task-protection/v1/state", url.trim_end_matches('/')),
                http: HttpClient::with_idle_connections(1),
            })
        };
        Self(Mutex::new(ProtectionState {
            backend,
            status: Status::Off,
            since: None,
            until: None,
            blocked: false,
        }))
    }

    pub(super) fn enable(&self) -> bool {
        self.0
            .lock()
            .expect("protection")
            .set(true, Duration::from_secs(5))
    }

    pub(super) fn clear(&self, draining: bool) {
        let mut state = self.0.lock().expect("protection");
        if state.status != Status::Off {
            state.set(false, Duration::from_secs(if draining { 2 } else { 30 }));
        }
    }

    pub(super) fn reacquire(&self) -> bool {
        let mut state = self.0.lock().expect("protection");
        if state.blocked && state.status != Status::Off {
            return false;
        }
        if !state.set(true, Duration::from_secs(5)) || state.blocked && state.status != Status::On {
            return false;
        }
        state.blocked = false;
        true
    }

    pub(super) fn blocked(&self) -> bool {
        self.0.lock().expect("protection").blocked
    }

    pub(super) fn protected(&self) -> bool {
        self.0.lock().expect("protection").status == Status::On
    }

    pub(super) fn spells(&self) -> bool {
        self.0.lock().expect("protection").spells()
    }

    pub(super) fn spell_over(&self) -> bool {
        let state = self.0.lock().expect("protection");
        state.spells()
            && state
                .since
                .is_some_and(|since| since.elapsed() > Duration::from_hours(1))
    }
}

impl ProtectionState {
    fn spells(&self) -> bool {
        matches!(self.backend, Some(Backend::Ecs { .. }))
    }

    fn set(&mut self, enabled: bool, timeout: Duration) -> bool {
        let Some(backend) = &self.backend else {
            return true;
        };
        let sent = Instant::now();
        let answer = backend.set(enabled, timeout);
        if self.until.is_some_and(|until| Instant::now() >= until) {
            self.status = Status::Off;
        }
        match answer {
            Ok(Answer::Success) => {
                if enabled && self.status == Status::Off {
                    self.since = Some(sent);
                }
                self.status = if enabled { Status::On } else { Status::Off };
                self.until = (enabled && self.spells()).then_some(sent + WINDOW);
            }
            Ok(Answer::Refused(failure)) => {
                eprintln!("scale-in protection was refused: {}", failure.description());
                self.blocked |= enabled && failure.deployment_blocked();
                if enabled && failure.deployment_blocked() && self.status != Status::On {
                    return false;
                }
                if !enabled {
                    self.status = Status::Unknown;
                }
            }
            Err(error) => {
                eprintln!("setting scale-in protection to {enabled} failed: {error}");
                if !enabled || self.status != Status::On {
                    if enabled && self.status == Status::Off {
                        self.since = Some(sent);
                    }
                    if enabled && self.spells() {
                        self.until = Some(sent + WINDOW);
                    }
                    self.status = Status::Unknown;
                }
            }
        }
        true
    }
}

enum Answer {
    Success,
    Refused(Failure),
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Failure {
    Detail {
        #[serde(rename = "Reason")]
        reason: String,
    },
    Text(String),
}

impl Failure {
    fn deployment_blocked(&self) -> bool {
        matches!(self, Self::Detail { reason } if reason == "DEPLOYMENT_BLOCKED")
    }

    fn description(&self) -> &str {
        match self {
            Self::Detail { reason } | Self::Text(reason) => reason,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "PascalCase")]
struct EcsRequest {
    protection_enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_in_minutes: Option<u16>,
}

#[derive(Deserialize)]
struct EcsReply {
    error: Option<Failure>,
    failure: Option<Failure>,
}

impl Backend {
    fn set(&self, enabled: bool, timeout: Duration) -> Result<Answer> {
        match self {
            Self::Command(command) => {
                let mut args = command[1..].iter().map(Into::into).collect::<Vec<_>>();
                args.push(if enabled { "on" } else { "off" }.into());
                let child = Supervised::spawn(&ChildSpec {
                    program: command[0].clone().into(),
                    args,
                    env: Vec::new(),
                    dir: PathBuf::from("."),
                    output: ChildOutput::Inherit,
                    oom_score: None,
                    mutation_lease: None,
                })?;
                let result = child.wait_until(Instant::now() + timeout)?;
                if result.timed_out || result.result.code != 0 {
                    bail!("protection command exited with code {}", result.result.code);
                }
                Ok(Answer::Success)
            }
            Self::Ecs { url, http } => ecs(url, http, enabled, timeout),
        }
    }
}

fn ecs(url: &str, http: &HttpClient, enabled: bool, timeout: Duration) -> Result<Answer> {
    let payload = EcsRequest {
        protection_enabled: enabled,
        expires_in_minutes: enabled.then_some(180),
    };
    let request = Request::put(url)
        .header("Content-Type", "application/json")
        .body(serde_json::to_vec(&payload)?)?;
    let reply = http.send(
        request,
        HttpTimeout {
            total: Some(timeout),
            ..HttpTimeout::default()
        },
    )?;
    let status = reply.status();
    let text = read_http_text(reply.into_body().into_reader(), 64 * 1024)?;
    let result: EcsReply = serde_json::from_str(&text)?;
    Ok(result.failure.or(result.error).map_or_else(
        || {
            if status.is_success() {
                Answer::Success
            } else {
                Answer::Refused(Failure::Text(status.to_string()))
            }
        },
        Answer::Refused,
    ))
}

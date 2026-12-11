mod endpoint;
mod events;

pub(crate) use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction};

use std::env;
use std::io::BufReader;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use holbuild_core::http_types::{Request, Response, StatusCode};
use holbuild_core::{
    ActionEvent, ActionState, BatchEvent, BatchEventReader, BatchState, BatchStreamEvent,
    BatchSubmission, CancelReply, HttpBody, HttpClient, HttpTimeout, SubmitReply, read_http_text,
};
use uuid::Uuid;

use crate::cancellation::Interrupt;
use crate::command_summary::{FleetSummary, fleet_now};

use self::endpoint::Endpoint;
use self::events::Events;

const REPLY_BYTES: u64 = 1 << 20;
const REQUEST_TIME: Duration = Duration::from_mins(1);
// The coordinator sends a blank line every 15 seconds on a quiet stream.
const STREAM_STALL: Duration = Duration::from_secs(30);
const INTERRUPT_TIME: Duration = Duration::from_secs(5);

pub(crate) fn open_cache(command: &str, url: Option<&str>) -> Result<CacheClient> {
    crate::cache_config::RemoteConfig::default()
        .client(url, crate::project::offline())?
        .with_context(|| format!("{command} needs a remote cache: pass --remote-cache URL"))
}

pub(crate) struct SubmitOptions<'a> {
    pub(crate) kind: SubmitKind<'a>,
    pub(crate) max_heap: Option<u32>,
    pub(crate) wait_unreachable: bool,
    pub(crate) reattach: Option<String>,
    pub(crate) detach: bool,
}

pub(crate) enum SubmitKind<'a> {
    Run { profile: Option<&'a str> },
    Build(BuildRequest<'a>),
}

#[derive(Clone, Copy)]
pub(crate) enum OnUnreachable<'a> {
    Cancel,
    LeaveRunning,
    Reattach(&'a str),
}

impl<'a> From<Option<&'a str>> for OnUnreachable<'a> {
    fn from(reattach: Option<&'a str>) -> Self {
        reattach.map_or(Self::Cancel, Self::Reattach)
    }
}

pub(crate) struct BuildRequest<'a> {
    pub(crate) checkout: &'a str,
    pub(crate) fail_fast: bool,
    pub(crate) priority: i32,
    pub(crate) speculative_loading: Option<u32>,
    pub(crate) probe: bool,
}

impl SubmitKind<'_> {
    fn query(&self, url: &mut url::Url) {
        let mut query = url.query_pairs_mut();
        match self {
            Self::Run { profile } => {
                query.append_pair("class", "run");
                if let Some(profile) = profile {
                    query.append_pair("profile", profile);
                }
            }
            Self::Build(build) => {
                if build.fail_fast {
                    query.append_pair("fail_fast", "true");
                }
                if build.priority != 0 {
                    query.append_pair("priority", &build.priority.to_string());
                }
                if let Some(limit) = build.speculative_loading {
                    query.append_pair("speculative_loading", &limit.to_string());
                }
            }
        }
    }
}

pub(crate) struct Coordinator {
    service: Endpoint,
    requests: HttpClient,
}

impl Coordinator {
    pub(crate) fn new(endpoint: &str) -> Result<Self> {
        let service = Endpoint::new(
            endpoint,
            "remote coordinator",
            "HOLBUILD_REMOTE_EXEC_CURL_CONFIG",
        )?;
        Ok(Self {
            service,
            requests: HttpClient::new(),
        })
    }

    pub(crate) fn run_batch(
        &self,
        batch: &BatchSubmission,
        options: &SubmitOptions<'_>,
        summary: &mut FleetSummary,
        submitted_action: impl FnOnce(),
        observe: impl FnMut(&holbuild_core::ActionEvent, &mut FleetSummary, &HttpClient),
    ) -> Result<BatchOutcome> {
        let stream = HttpClient::new();
        let cancel = stream.clone();
        let interrupt = Interrupt::install(|| cancel.cancel())?;
        let request_id = Uuid::new_v4().to_string();
        let start = fleet_now();
        let submitted = self.submit(batch, options, &request_id, &stream, &interrupt);
        if let Ok(id) = &submitted {
            summary.submitted(id);
        }
        summary.phase("remote_exec.submit", start);
        let id = submitted
            .as_ref()
            .map_or(request_id.as_str(), String::as_str);
        let result = submitted.as_ref().ok().map(|id| {
            eprintln!("holbuild: remote batch {id}");
            submitted_action();
            if options.detach {
                Ok(BatchOutcome {
                    id: id.clone(),
                    verdict: None,
                    events: Events::default(),
                })
            } else {
                let on_unreachable = match options.kind {
                    SubmitKind::Run { .. } => OnUnreachable::LeaveRunning,
                    SubmitKind::Build(_) => options.reattach.as_deref().into(),
                };
                summary.followed(id, |summary| {
                    self.follow(id, &stream, &interrupt, summary, on_unreachable, observe)
                })
            }
        });
        if interrupt.stopped() {
            if !options.detach {
                self.interrupted(id);
            }
            bail!("interrupted");
        }
        submitted?;
        result.expect("a submitted batch was handled")
    }

    pub(crate) fn attach(
        &self,
        id: &str,
        summary: &mut FleetSummary,
        on_unreachable: OnUnreachable<'_>,
    ) -> Result<BatchOutcome> {
        let stream = HttpClient::new();
        let cancel = stream.clone();
        let interrupt = Interrupt::install(|| cancel.cancel())?;
        let result = summary.followed(id, |summary| {
            self.follow(
                id,
                &stream,
                &interrupt,
                summary,
                on_unreachable,
                |_, _, _| {},
            )
        });
        if interrupt.stopped() {
            self.interrupted(id);
            bail!("interrupted");
        }
        result
    }

    fn submit(
        &self,
        batch: &BatchSubmission,
        options: &SubmitOptions<'_>,
        id: &str,
        client: &HttpClient,
        interrupt: &Interrupt,
    ) -> Result<String> {
        let body = batch.to_string();
        let mut url = self.service.route(&["v1", "batches"]);
        options.kind.query(&mut url);
        if let Some(max) = options.max_heap {
            url.query_pairs_mut()
                .append_pair("max_heap_mb", &max.to_string());
        }
        if let SubmitKind::Build(build) = &options.kind {
            url.query_pairs_mut()
                .append_pair("probe", if build.probe { "true" } else { "false" });
        }
        let mut delays = retry_delays().into_iter();
        loop {
            let mut request = Request::post(url.as_str())
                .header("Content-Type", "text/plain")
                .header("Holbuild-Batch-Id", id);
            if let SubmitKind::Build(build) = &options.kind {
                request = request.header("Holbuild-Checkout", build.checkout);
            }
            let request = request.body(body.as_bytes())?;
            let response = self
                .service
                .send(client, request, request_timeout(REQUEST_TIME));
            let (reason, retryable) = match response {
                Ok(response) => {
                    let status = response.status();
                    let text = read_http_text(response.into_body().into_reader(), REPLY_BYTES)?;
                    if status == StatusCode::CREATED {
                        let reply: SubmitReply =
                            serde_json::from_str(&text).with_context(|| {
                                format!("coordinator answered without a batch_id: {text}")
                            })?;
                        return Ok(reply.batch_id);
                    }
                    (
                        format!(
                            "coordinator refused the batch (HTTP {}): {text}",
                            status.as_u16()
                        ),
                        status.is_server_error() || status == StatusCode::TOO_MANY_REQUESTS,
                    )
                }
                Err(error) => (
                    format!(
                        "could not reach the coordinator at {}: {error:#}",
                        self.service.address()
                    ),
                    options.wait_unreachable,
                ),
            };
            let Some(delay) = delays.next().filter(|_| retryable && !interrupt.stopped()) else {
                bail!("{reason}");
            };
            eprintln!("holbuild: {reason}; retrying");
            interrupt.delay(delay)?;
        }
    }

    fn follow(
        &self,
        id: &str,
        client: &HttpClient,
        interrupt: &Interrupt,
        summary: &mut FleetSummary,
        on_unreachable: OnUnreachable<'_>,
        mut observe: impl FnMut(&holbuild_core::ActionEvent, &mut FleetSummary, &HttpClient),
    ) -> Result<BatchOutcome> {
        let url = self.service.route(&["v1", "batches", id, "events"]);
        let mut delays = retry_delays().into_iter();
        let mut events = Events::default();
        loop {
            let request = Request::get(url.as_str()).body(())?;
            let response = self.service.send(
                client,
                request,
                HttpTimeout {
                    connect: None,
                    total: None,
                    stall: Some(STREAM_STALL),
                },
            );
            let before = events.changes();
            let problem = match response {
                Ok(response) if response.status().is_success() => {
                    match read_stream(response, &mut events, |action| {
                        summary.action(id, action);
                        observe(action, summary, client);
                    }) {
                        Ok(Some(verdict)) => {
                            events.report_end(id, verdict.state);
                            return Ok(BatchOutcome {
                                id: id.to_owned(),
                                verdict: Some(verdict),
                                events,
                            });
                        }
                        Ok(None) => format!("lost the event stream for batch {id}"),
                        Err(error) => format!("lost the event stream for batch {id}: {error:#}"),
                    }
                }
                Ok(response) if response.status().is_server_error() => server_error(response, id),
                Ok(response) => {
                    let status = response.status().as_u16();
                    let text = read_http_text(response.into_body().into_reader(), REPLY_BYTES)?;
                    let cancelled = if !matches!(on_unreachable, OnUnreachable::LeaveRunning)
                        && self.cancel(id, REQUEST_TIME)
                    {
                        ", cancelled the batch"
                    } else {
                        ""
                    };
                    bail!("batch {id} can't be followed (HTTP {status}): {text}{cancelled}");
                }
                Err(error) => format!("lost the event stream for batch {id}: {error:#}"),
            };
            if interrupt.stopped() {
                bail!("interrupted");
            }
            let delay = if before == events.changes() {
                delays.next()
            } else {
                delays = retry_delays().into_iter();
                Some(Duration::from_secs(1))
            };
            let Some(delay) = delay else {
                if matches!(on_unreachable, OnUnreachable::LeaveRunning) {
                    bail!("{problem}; batch {id} is left running");
                }
                let progress = events.progress();
                let suffix = if let OnUnreachable::Reattach(args) = on_unreachable {
                    format!("; reattach with --attach {id}{args}")
                } else if self.cancel(id, REQUEST_TIME) {
                    ", cancelled the batch".to_owned()
                } else {
                    String::new()
                };
                bail!("{problem}; {progress}{suffix}");
            };
            eprintln!("holbuild: {problem}; reattaching");
            interrupt.delay(delay)?;
        }
    }

    fn interrupted(&self, id: &str) {
        if env::var("HOLBUILD_KEEP_BATCH_ON_INTERRUPT").as_deref() == Ok("1") {
            eprintln!("holbuild: left remote batch {id} running; reattach with --attach {id}");
        } else if self.cancel(id, INTERRUPT_TIME) {
            eprintln!("holbuild: cancelled remote batch {id}");
        }
    }

    pub(crate) fn late_cancelled_logs(&self, batch: &BatchOutcome) -> Result<Vec<ActionEvent>> {
        let client = HttpClient::new();
        let cancel = client.clone();
        let interrupt = Interrupt::install(move || cancel.cancel())?;
        let result = self.read_cancelled_logs(batch, &client);
        if interrupt.stopped() {
            bail!("interrupted");
        }
        match result {
            Ok(logs) => Ok(logs),
            Err(error) => {
                eprintln!(
                    "holbuild: warning: could not read the logs of remote batch {}: {error:#}",
                    batch.id
                );
                Ok(Vec::new())
            }
        }
    }

    fn read_cancelled_logs(
        &self,
        batch: &BatchOutcome,
        client: &HttpClient,
    ) -> Result<Vec<ActionEvent>> {
        let url = self.service.route(&["v1", "batches", &batch.id, "events"]);
        let request = Request::get(url.as_str()).body(())?;
        let response = self
            .service
            .send(client, request, request_timeout(REQUEST_TIME))?;
        let status = response.status();
        let reader = response.into_body().into_reader();
        if !status.is_success() {
            bail!(
                "(HTTP {}): {}",
                status.as_u16(),
                read_http_text(reader, REPLY_BYTES)?
            );
        }
        let mut reader = BatchEventReader::new(BufReader::new(reader));
        let mut logs = Vec::new();
        while let Some(BatchStreamEvent::Action(action)) = reader.read()? {
            if action.state == ActionState::Cancelled
                && action.log_sha256.is_some()
                && !batch.events.saw_active_log(&action)
            {
                logs.push(*action);
            }
        }
        Ok(logs)
    }

    fn cancel(&self, id: &str, time: Duration) -> bool {
        let response = (|| {
            let url = self.service.route(&["v1", "batches", id, "cancel"]);
            let request = Request::post(url.as_str()).body(&[] as &[u8])?;
            let response = self
                .service
                .send(&self.requests, request, request_timeout(time))?;
            let status = response.status();
            let text = read_http_text(response.into_body().into_reader(), REPLY_BYTES)?;
            if !status.is_success() {
                bail!("(HTTP {}): {text}", status.as_u16());
            }
            Ok(serde_json::from_str::<CancelReply>(&text)?.state == BatchState::Cancelled)
        })();
        match response {
            Ok(cancelled) => cancelled,
            Err(error) => {
                eprintln!("holbuild: warning: could not cancel remote batch {id} {error:#}");
                false
            }
        }
    }
}

pub(crate) struct BatchOutcome {
    pub(crate) id: String,
    pub(crate) verdict: Option<BatchEvent>,
    events: Events,
}

impl BatchOutcome {
    pub(crate) fn progress(&self) -> String {
        self.events.progress()
    }

    pub(crate) fn verdict_message(&self, verdict: &BatchEvent) -> String {
        let state = match verdict.state {
            BatchState::Cancelled => "cancelled",
            BatchState::Failed => "failed",
            BatchState::Running => "running",
            BatchState::Done => "finished",
        };
        let failure = verdict
            .failure
            .as_ref()
            .map_or_else(String::new, |reason| format!(": {reason}"));
        format!("batch {} {state}{failure}; {}", self.id, self.progress())
    }

    pub(crate) fn actions(&self) -> impl Iterator<Item = &holbuild_core::ActionEvent> {
        self.events.actions()
    }

    pub(crate) fn action(&self, key: &str) -> Option<&holbuild_core::ActionEvent> {
        self.events.action(key)
    }
}

fn read_stream(
    response: Response<HttpBody>,
    events: &mut Events,
    mut observe: impl FnMut(&holbuild_core::ActionEvent),
) -> Result<Option<BatchEvent>> {
    let mut reader = BatchEventReader::new(BufReader::new(response.into_body().into_reader()));
    while let Some(event) = reader.read()? {
        match event {
            BatchStreamEvent::Action(action) => {
                observe(&action);
                events.update(*action);
            }
            BatchStreamEvent::Batch(verdict) => return Ok(Some(verdict)),
        }
    }
    Ok(None)
}

fn server_error(response: Response<HttpBody>, id: &str) -> String {
    let code = response.status().as_u16();
    let mut reason =
        format!("the coordinator answered HTTP {code} to the event stream for batch {id}");
    let body = response.into_body().into_reader();
    if let Ok(text) = read_http_text(body, REPLY_BYTES) {
        let detail = text.trim();
        if !detail.is_empty() {
            reason.push_str(": ");
            reason.push_str(detail);
        }
    }
    reason
}

fn request_timeout(time: Duration) -> HttpTimeout {
    HttpTimeout {
        connect: None,
        total: Some(time),
        stall: Some(time),
    }
}

fn retry_delays() -> Vec<Duration> {
    if let Ok(delays) = env::var("HOLBUILD_TEST_RETRY_DELAYS") {
        return delays
            .split(',')
            .filter_map(|delay| delay.parse().ok())
            .map(Duration::from_secs)
            .collect();
    }
    [1, 2, 4]
        .into_iter()
        .chain(std::iter::repeat_n(8, 43))
        .map(Duration::from_secs)
        .collect()
}

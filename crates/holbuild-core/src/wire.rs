use std::io::{self, BufRead, Read};

use serde::{Deserialize, Serialize};

const EVENT_BYTES: u64 = 256 * 1024;

/// POST /v1/batches reply. The ID is opaque to the driver.
#[derive(Debug, Deserialize, Serialize)]
pub struct SubmitReply {
    pub batch_id: String,
}

/// GET /v1/batches/{id} reply.
#[derive(Debug, Deserialize, Serialize)]
pub struct BatchReply<A = ActionEvent> {
    pub batch_id: String,
    #[serde(flatten)]
    pub outcome: BatchEvent,
    pub actions: Vec<A>,
}

/// POST /v1/batches/{id}/cancel reply.
#[derive(Debug, Deserialize, Serialize)]
pub struct CancelReply {
    pub state: BatchState,
}

/// The states a coordinator reports for a batch.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum BatchState {
    Running,
    Done,
    Failed,
    Cancelled,
}

/// A batch state from the event stream.
#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct BatchEvent {
    pub state: BatchState,
    pub failure: Option<String>,
}

/// A coordinator's view of an action's state.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ActionState {
    Waiting,
    Ready,
    Running,
    Done,
    Failed,
    Cancelled,
    Skipped,
}

/// The action information used to report progress and restore logs.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct ActionEvent {
    pub input_key: String,
    pub theory: String,
    pub state: ActionState,
    pub tier: Option<String>,
    #[serde(default)]
    pub attempts: u32,
    pub last_failure: Option<String>,
    pub log_sha256: Option<String>,
    pub failure_detail: Option<String>,
    pub log_inline: Option<String>,
    pub held_by: Option<String>,
    pub held_since: Option<String>,
    /// Latest attempt's timestamps, phase durations and peak metadata.
    pub timings: Option<std::collections::BTreeMap<String, u64>>,
}

/// A nonempty line from GET /v1/batches/{id}/events.
#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum BatchStreamEvent<A = ActionEvent> {
    Action(Box<A>),
    Batch(BatchEvent),
}

/// Bounded line framing for coordinator events. Blank keepalive lines are discarded.
pub struct BatchEventReader<R> {
    body: R,
    line: Vec<u8>,
}

impl<R: BufRead> BatchEventReader<R> {
    pub fn new(body: R) -> Self {
        Self {
            body,
            line: Vec::new(),
        }
    }

    /// Reads the next nonempty event, or EOF when the coordinator closes the stream.
    ///
    /// # Errors
    /// Returns transport errors and rejects oversized, truncated and malformed events.
    pub fn read(&mut self) -> io::Result<Option<BatchStreamEvent>> {
        loop {
            self.line.clear();
            let read = self
                .body
                .by_ref()
                .take(EVENT_BYTES + 1)
                .read_until(b'\n', &mut self.line);
            if let Err(error) = &read
                && !self.line.is_empty()
            {
                return Err(io::Error::new(
                    error.kind(),
                    format!("truncated remote event: {error}"),
                ));
            }
            let read = read?;
            if read == 0 {
                return Ok(None);
            }
            if read as u64 > EVENT_BYTES {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "remote event exceeds size limit",
                ));
            }
            if self.line.last() != Some(&b'\n') {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated remote event",
                ));
            }
            if !self.line.iter().all(u8::is_ascii_whitespace) {
                return serde_json::from_slice(&self.line)
                    .map(Some)
                    .map_err(io::Error::from);
            }
        }
    }
}

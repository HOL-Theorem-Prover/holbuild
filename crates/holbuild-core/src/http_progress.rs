use std::io;
use std::time::{Duration, Instant};

use ureq::unversioned::transport::{Buffers, ConnectionDetails, Connector, NextTimeout, Transport};
use ureq::{Error, Timeout};

/// Wraps the standard connector (including its cancellation handles) with
/// curl's cache transfer speed floor of one byte per second.
#[derive(Debug)]
pub(crate) struct ProgressConnector {
    pub(crate) head: bool,
}

impl<T: Transport> Connector<T> for ProgressConnector {
    type Out = Metered<T>;

    fn connect(
        &self,
        _: &ConnectionDetails<'_>,
        chained: Option<T>,
    ) -> Result<Option<Metered<T>>, Error> {
        Ok(chained.map(|inner| Metered {
            inner,
            window: None,
            head: self.head,
        }))
    }
}

#[derive(Debug)]
pub(crate) struct Metered<T> {
    inner: T,
    window: Option<Window>,
    head: bool,
}

impl<T: Transport> Transport for Metered<T> {
    fn buffers(&mut self) -> &mut dyn Buffers {
        self.inner.buffers()
    }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), Error> {
        let timeout = self.deadline(timeout, Timeout::PerWrite)?;
        self.inner.transmit_output(amount, timeout)?;
        self.account(amount);
        Ok(())
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, Error> {
        let timeout = self.deadline(timeout, Timeout::PerRead)?;
        let before = self.inner.buffers().input().len();
        let ready = self.inner.await_input(timeout)?;
        let after = self.inner.buffers().input().len();
        self.account(after.saturating_sub(before));
        if ready && self.head {
            normalize_head(self.inner.buffers());
        }
        Ok(ready)
    }

    fn is_open(&mut self) -> bool {
        self.inner.is_open()
    }

    fn is_tls(&self) -> bool {
        self.inner.is_tls()
    }
}

// Bazel-remote reports an unknown size for S3-only blobs as Content-Length: -1.
// A HEAD never has a body, and its transport closes after the response.
fn normalize_head(buffers: &mut dyn Buffers) {
    let input = buffers.input();
    let mut headers = [httparse::EMPTY_HEADER; 128];
    let mut response = httparse::Response::new(&mut headers);
    if !matches!(response.parse(input), Ok(httparse::Status::Complete(_))) {
        return;
    }
    let Some(length) = response
        .headers
        .iter()
        .find(|field| field.name.eq_ignore_ascii_case("content-length") && field.value == b"-1")
    else {
        return;
    };
    let offset = length.value.as_ptr().addr() - input.as_ptr().addr();
    let mut normalized = input.to_vec();
    normalized[offset..offset + 2].copy_from_slice(b"0 ");
    buffers.input_consume(normalized.len());
    buffers.input_append_buf()[..normalized.len()].copy_from_slice(&normalized);
    buffers.input_appended(normalized.len());
}

impl<T> Metered<T> {
    fn deadline(
        &mut self,
        mut timeout: NextTimeout,
        direction: Timeout,
    ) -> Result<NextTimeout, Error> {
        let budget = if direction == Timeout::PerRead {
            timeout.per_read
        } else {
            timeout.per_write
        };
        let Some(budget) = budget.map(|budget| *budget) else {
            self.window = None;
            return Ok(timeout);
        };
        let now = Instant::now();
        if self
            .window
            .as_ref()
            .is_none_or(|window| window.direction != direction || window.budget != budget)
        {
            self.window = Some(Window {
                started: now,
                bytes: 0,
                budget,
                direction,
            });
        }
        let window = self.window.as_mut().expect("transfer window");
        let remaining = window.remaining(now)?.into();
        if remaining < timeout.after {
            timeout.after = remaining;
            timeout.reason = direction;
        }
        Ok(timeout)
    }

    fn account(&mut self, amount: usize) {
        if let Some(window) = &mut self.window {
            window.bytes = window.bytes.saturating_add(amount as u64);
        }
    }
}

#[derive(Debug)]
struct Window {
    started: Instant,
    bytes: u64,
    budget: Duration,
    direction: Timeout,
}

impl Window {
    fn remaining(&mut self, now: Instant) -> Result<Duration, Error> {
        let elapsed = now.duration_since(self.started);
        let earned = Duration::from_secs(self.bytes);
        if elapsed < self.budget {
            return Ok(if earned >= self.budget {
                self.budget
            } else {
                self.budget.saturating_sub(elapsed)
            });
        }
        if earned < elapsed {
            return Err(Error::Io(io::Error::new(
                io::ErrorKind::TimedOut,
                "remote transfer too slow",
            )));
        }
        self.started = now;
        self.bytes = 0;
        Ok(self.budget)
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use super::{Timeout, Window};

    #[test]
    fn full_window_requires_an_average_byte_per_second() {
        let started = Instant::now();
        let budget = Duration::from_secs(2);
        let mut window = Window {
            started,
            bytes: 1,
            budget,
            direction: Timeout::PerRead,
        };
        assert_eq!(
            window.remaining(started + Duration::from_secs(1)).unwrap(),
            Duration::from_secs(1)
        );
        assert!(window.remaining(started + budget).is_err());
        window.bytes = 3;
        assert_eq!(window.remaining(started + budget).unwrap(), budget);
        assert!(window.remaining(started + budget + budget).is_err());
    }
}

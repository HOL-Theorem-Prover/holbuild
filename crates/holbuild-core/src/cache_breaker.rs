use std::time::{Duration, Instant};

const FAILURES: u8 = 3;
const COOLDOWN: Duration = Duration::from_mins(1);

#[derive(Default)]
pub(crate) struct CacheBreaker {
    failures: u8,
    retry: Option<Instant>,
    probing: bool,
    generation: u64,
}

#[derive(Clone, Copy)]
pub(crate) struct Ticket {
    generation: u64,
    probe: bool,
}

impl CacheBreaker {
    pub(crate) fn tripped(&self) -> bool {
        self.retry.is_some()
    }

    pub(crate) fn admit(&mut self, now: Instant) -> Option<Ticket> {
        if self.probing || self.retry.is_some_and(|time| now < time) {
            return None;
        }
        let probe = self.retry.is_some();
        self.probing = probe;
        Some(Ticket {
            generation: self.generation,
            probe,
        })
    }

    pub(crate) fn record(&mut self, ticket: Ticket, failure: Option<&str>, now: Instant) {
        if ticket.generation != self.generation {
            return;
        }
        self.probing = false;
        if let Some(message) = failure {
            self.failures = self.failures.saturating_add(1);
            if self.failures >= FAILURES {
                self.retry = Some(now + COOLDOWN);
                self.generation += 1;
                let reason = if ticket.probe {
                    "a recovery probe failed"
                } else {
                    "3 requests in a row failed"
                };
                eprintln!(
                    "holbuild: warning: remote cache disabled for 60 seconds after {reason}; the last: {message}"
                );
            }
        } else {
            self.failures = 0;
            self.retry = None;
            if ticket.probe {
                eprintln!("holbuild: remote cache available again");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{COOLDOWN, CacheBreaker, FAILURES};
    use std::time::{Duration, Instant};

    #[test]
    fn an_answer_resets_failures_and_a_failed_probe_restarts_the_wait() {
        let start = Instant::now();
        let mut breaker = CacheBreaker::default();
        for failure in [Some("unreachable"), Some("unreachable"), None] {
            let ticket = breaker.admit(start).unwrap();
            breaker.record(ticket, failure, start);
        }
        for _ in 0..FAILURES {
            let ticket = breaker.admit(start).unwrap();
            breaker.record(ticket, Some("unreachable"), start);
        }
        assert!(breaker.admit(start + Duration::from_secs(59)).is_none());
        let next = start + COOLDOWN;
        let probe = breaker.admit(next).unwrap();
        assert!(breaker.admit(next).is_none());
        breaker.record(probe, Some("unreachable"), next);
        assert!(breaker.admit(next + Duration::from_secs(59)).is_none());
        let later = next + COOLDOWN;
        let probe = breaker.admit(later).unwrap();
        breaker.record(probe, None, later);
        assert!(breaker.admit(later).is_some());
    }

    #[test]
    fn only_a_current_generation_probe_can_reopen_the_breaker() {
        let start = Instant::now();
        let mut breaker = CacheBreaker::default();
        let delayed = breaker.admit(start).unwrap();
        for _ in 0..FAILURES {
            let ticket = breaker.admit(start).unwrap();
            breaker.record(ticket, Some("connection closed"), start);
        }
        breaker.record(delayed, None, start);
        assert!(breaker.admit(start).is_none());
        let probe = breaker.admit(start + COOLDOWN).unwrap();
        assert!(breaker.admit(start + COOLDOWN).is_none());
        breaker.record(probe, None, start + COOLDOWN);
        assert!(breaker.admit(start + COOLDOWN).is_some());
    }
}

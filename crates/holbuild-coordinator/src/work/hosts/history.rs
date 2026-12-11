use std::collections::HashSet;

use chrono::{DateTime, Utc};
use holbuild_core::{WorkerIdentity, WorkerKind};
use tokio::time::Instant;

use super::{HOST_TTL, Hosts, LeaseState, Sighting, TURNAROUND};
use crate::work::kind;
use crate::work::spans::{Observation, Spans};

impl Hosts {
    pub(in crate::work) fn observe_worker(&self, spans: &Spans, identity: &WorkerIdentity) {
        let Some(host) = &identity.host else { return };
        let Some(report) = self.reports.get(&host.id) else {
            return;
        };
        let Some(worker) = report.workers.get(&identity.worker) else {
            return;
        };
        let state = if worker.draining {
            Some("draining")
        } else {
            (worker.claims > 0).then_some("waiting")
        };
        worker.observe(
            spans,
            &host.id,
            &identity.worker,
            report.host.rank,
            state,
            Utc::now(),
        );
    }

    pub(in crate::work) fn observe_states(&mut self, spans: &Spans, at: DateTime<Utc>) {
        let now = Instant::now();
        self.leases.retain(|_, lease| lease.until > now);
        let busy: HashSet<_> = self
            .leases
            .values()
            .filter(|lease| lease.state != LeaseState::Finishing)
            .map(|lease| (lease.host.as_str(), lease.worker.as_str()))
            .collect();
        self.reports.retain(|host, report| {
            report.workers.retain(|worker, sighting| {
                if sighting.claims != 0 || busy.contains(&(host.as_str(), worker.as_str())) {
                    return true;
                }
                let age = now - sighting.at;
                if age >= HOST_TTL {
                    sighting.observe(spans, host, worker, report.host.rank, Some("gone"), at);
                    return false;
                }
                if age > TURNAROUND && !sighting.draining {
                    sighting.observe(spans, host, worker, report.host.rank, Some("quiet"), at);
                }
                true
            });
            let fresh = now - report.at < HOST_TTL;
            let retained = fresh
                || !report.workers.is_empty()
                || report.restored.is_some_and(|until| until > now);
            let disk_short = fresh
                && report
                    .host
                    .disk_free
                    .is_some_and(|bytes| bytes < super::MIN_DISK);
            let quarantined =
                disk_short || retained && report.failures.quarantined(WorkerKind::Ordinary);
            spans.observe(
                Observation {
                    host,
                    worker: None,
                    tiers: None,
                    kind: kind(WorkerKind::Ordinary),
                    rank: report.host.rank,
                    state: quarantined.then_some("quarantined"),
                },
                at,
            );
            retained
        });
    }
}

impl Sighting {
    fn observe(
        &self,
        spans: &Spans,
        host: &str,
        worker: &str,
        rank: u16,
        state: Option<&'static str>,
        at: DateTime<Utc>,
    ) {
        spans.observe(
            Observation {
                host,
                worker: Some(worker),
                tiers: Some(&self.tiers),
                kind: kind(self.kind),
                rank,
                state,
            },
            at,
        );
    }
}

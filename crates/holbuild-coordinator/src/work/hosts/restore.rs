use std::collections::{BTreeMap, HashSet};

use chrono::{DateTime, TimeDelta, Utc};
use holbuild_core::{WorkerHost, WorkerKind};
use tokio::time::Instant;
use uuid::Uuid;

use super::{Failures, HOST_TTL, HostedLease, Hosts, LeaseState, RESULT_TTL, Report};
use crate::work::Work;

struct LiveLease {
    attempt_token: Uuid,
    worker: String,
    host: Option<String>,
    kind: Option<String>,
    expires_at: DateTime<Utc>,
    host_workers: Option<i32>,
    tiers: Option<Vec<String>>,
}

struct RecentAttempt {
    attempt_token: Uuid,
    worker: String,
    host: String,
    kind: Option<String>,
    outcome: Option<String>,
    ended_at: Option<DateTime<Utc>>,
    expired_at: Option<DateTime<Utc>>,
    leased_at: DateTime<Utc>,
    host_workers: Option<i32>,
    received_at: Option<DateTime<Utc>>,
    returned: bool,
}

struct RecentBase {
    host: String,
    host_workers: i32,
    started_at: DateTime<Utc>,
}

struct Clocks {
    utc: DateTime<Utc>,
    monotonic: Instant,
}

impl Clocks {
    fn future(&self, deadline: DateTime<Utc>) -> Option<Instant> {
        (deadline - self.utc)
            .to_std()
            .ok()
            .filter(|left| !left.is_zero())
            .map(|left| self.monotonic + left)
    }
}

impl Work {
    pub(crate) async fn restore_room(&self) -> Result<(), sqlx::Error> {
        let now = Clocks {
            utc: Utc::now(),
            monotonic: Instant::now(),
        };
        let result_ttl = TimeDelta::from_std(RESULT_TTL).expect("result TTL fits chrono");
        let host_ttl = TimeDelta::from_std(HOST_TTL).expect("host TTL fits chrono");
        let revocation = self.settings.lease_seconds + 2;
        let mut connection = self.db.acquire().await?;
        let leases = sqlx::query_file_as!(LiveLease, "sql/spans/live_room_leases.sql")
            .fetch_all(&mut *connection)
            .await?;
        let attempts = sqlx::query_file_as!(
            RecentAttempt,
            "sql/spans/recent_room_attempts.sql",
            now.utc - result_ttl,
            f64::from(revocation)
        )
        .fetch_all(&mut *connection)
        .await?;
        let bases = sqlx::query_file_as!(
            RecentBase,
            "sql/spans/recent_check_hosts.sql",
            now.utc - host_ttl
        )
        .fetch_all(&mut *connection)
        .await?;
        let mut hosts = self.hosts.lock().expect("host mutex");
        hosts.restore_attempts(&leases, attempts, &now, i64::from(revocation));
        for lease in leases {
            hosts.restore_live(lease, &now);
        }
        for base in bases {
            hosts.restore_base(
                &base.host,
                Some(base.host_workers),
                &now,
                base.started_at + host_ttl,
            );
        }
        Ok(())
    }
}

impl Hosts {
    fn restore_attempts(
        &mut self,
        live: &[LiveLease],
        attempts: Vec<RecentAttempt>,
        now: &Clocks,
        revocation: i64,
    ) {
        let busy: HashSet<_> = live
            .iter()
            .filter_map(|row| row.host.as_deref().map(|host| (host, row.worker.as_str())))
            .collect();
        for row in attempts {
            let at = row.received_at.or(row.ended_at).unwrap_or(row.leased_at);
            let delay = if row.outcome.as_deref() == Some("revoked") && row.received_at.is_none() {
                TimeDelta::seconds(revocation)
            } else {
                TimeDelta::from_std(RESULT_TTL).expect("result TTL fits chrono")
            };
            let deadline = at + delay;
            let Some(until) = now.future(deadline) else {
                continue;
            };
            let kind = parse_kind(row.kind.as_deref());
            if kind == WorkerKind::Check {
                self.restore_base(&row.host, row.host_workers, now, deadline);
            }
            if row.finished() && !busy.contains(&(row.host.as_str(), row.worker.as_str())) {
                self.leases.insert(
                    row.attempt_token,
                    HostedLease {
                        host: row.host,
                        worker: row.worker,
                        kind,
                        until,
                        state: LeaseState::Finishing,
                        burst: false,
                    },
                );
            }
        }
    }

    fn restore_live(&mut self, row: LiveLease, now: &Clocks) {
        let Some(host) = row.host else { return };
        let Some(until) = now.future(row.expires_at) else {
            return;
        };
        let kind = parse_kind(row.kind.as_deref());
        if kind == WorkerKind::Check {
            self.restore_base(&host, row.host_workers, now, row.expires_at);
        }
        self.leases.insert(
            row.attempt_token,
            HostedLease {
                host,
                worker: row.worker,
                kind,
                until,
                state: LeaseState::Restored,
                burst: row
                    .tiers
                    .is_some_and(|tiers| tiers.iter().any(|tier| tier == "high")),
            },
        );
    }

    fn restore_base(
        &mut self,
        host: &str,
        base: Option<i32>,
        now: &Clocks,
        deadline: DateTime<Utc>,
    ) {
        let Some(until) = now.future(deadline) else {
            return;
        };
        let Some(base) = base.and_then(|number| u32::try_from(number).ok()) else {
            return;
        };
        let entry = self
            .reports
            .entry(host.to_owned())
            .or_insert_with(|| Report {
                host: WorkerHost {
                    id: host.to_owned(),
                    ..WorkerHost::default()
                },
                at: now.monotonic - HOST_TTL,
                base: None,
                restored: None,
                failures: Failures::default(),
                workers: BTreeMap::new(),
            });
        entry.restored = Some(entry.restored.map_or(until, |existing| existing.max(until)));
        entry.base = Some(base);
    }
}

impl RecentAttempt {
    fn finished(&self) -> bool {
        self.ended_at.is_some()
            && self.expired_at.is_none()
            && !self.returned
            && !matches!(
                self.outcome.as_deref(),
                Some("declined" | "memory_refused" | "give_back" | "unheld" | "expired")
            )
    }
}

fn parse_kind(kind: Option<&str>) -> WorkerKind {
    match kind {
        Some("check") => WorkerKind::Check,
        _ => WorkerKind::Ordinary,
    }
}

use std::cmp::Reverse;
use std::collections::{BTreeMap, HashSet};

use holbuild_core::{WorkerIdentity, WorkerKind, WorkerTier};
use tokio::time::Instant;

use super::{HOST_TTL, Hosts, LeaseState, Report, Sighting, TURNAROUND};
use crate::work::Work;
use crate::work::claims::Poll;
use crate::work::queue::Packing;

#[derive(Clone, Copy)]
pub(in crate::work) struct Demand {
    ready: usize,
    tier: WorkerTier,
    ahead: bool,
}

impl Demand {
    pub(in crate::work) fn for_tier(tier: &str, ready: usize, ahead: bool) -> Self {
        let tier = if tier == "high" {
            WorkerTier::High
        } else {
            WorkerTier::Standard
        };
        Self { ready, tier, ahead }
    }

    fn burst(self) -> bool {
        self.ahead || self.tier == WorkerTier::High
    }
}

struct Rated<'a> {
    host: &'a str,
    burst: bool,
    rank: u16,
    workers: usize,
    slots: usize,
    leased: usize,
}

impl Rated<'_> {
    fn order(&self) -> (bool, u16, Reverse<usize>, &str) {
        (
            self.burst,
            self.rank,
            Reverse(self.workers * usize::from(self.burst)),
            self.host,
        )
    }
}

impl Work {
    pub(crate) fn spilled(&self, host: &str) -> bool {
        self.hosts
            .lock()
            .expect("host mutex")
            .burst_ranks(Instant::now(), self.settings.on_demand_hosts)
            .get(host)
            == Some(&2)
    }

    pub(in crate::work) fn host_may_build(&self, poll: &Poll, demand: Demand) -> bool {
        let identity = &poll.request.identity;
        let Some(host) = &identity.host else {
            return true;
        };
        let observed = *self.telemetry.packing.lock().expect("packing counts mutex");
        self.hosts.lock().expect("host mutex").allows(
            identity,
            &host.id,
            demand,
            observed,
            self,
            Instant::now(),
        )
    }

    pub(in crate::work) fn claim_activity<'a>(
        &'a self,
        identity: &'a WorkerIdentity,
        ahead: bool,
    ) -> ClaimActivity<'a> {
        let mut hosts = self.hosts.lock().expect("host mutex");
        hosts.activity(identity, ahead, true);
        hosts.observe_worker(&self.spans, identity);
        ClaimActivity {
            work: self,
            identity,
            ahead,
        }
    }
}

impl Hosts {
    fn allows(
        &self,
        identity: &WorkerIdentity,
        host: &str,
        demand: Demand,
        snapshot: Packing,
        work: &Work,
        now: Instant,
    ) -> bool {
        if identity.kind == WorkerKind::Check {
            return true;
        }
        let mut hosts = self.capacity(demand, work, now);
        hosts.sort_by(|left, right| left.order().cmp(&right.order()));
        let count = if demand.tier == WorkerTier::High {
            snapshot.high_builds
        } else {
            snapshot.builds
        };
        let needed = demand.ready.max(count);
        let budget = if demand.burst() {
            needed + hosts.iter().map(|rank| rank.leased).sum::<usize>()
        } else {
            needed
                .saturating_add(self.ordinary(now).count())
                .max(work.telemetry.warm())
        };
        let claimable = if demand.tier == WorkerTier::High {
            snapshot.high_claimable
        } else {
            snapshot.standard_claimable
        };
        let Some(own) = hosts.iter().find(|candidate| candidate.host == host) else {
            return true;
        };
        let ahead_slots = hosts
            .iter()
            .take_while(|candidate| candidate.host != host)
            .map(|row| row.slots)
            .sum::<usize>();
        if identity.tier == WorkerTier::High && ahead_slots >= budget {
            return false;
        }
        hosts
            .iter()
            .filter(|row| row.order() < own.order())
            .map(|row| {
                self.reports[row.host]
                    .workers
                    .values()
                    .filter(|worker| worker.available(now, demand) && worker.claims > 0)
                    .count()
            })
            .sum::<usize>()
            < if demand.ahead {
                1
            } else {
                claimable.max(demand.ready).max(1)
            }
    }

    fn capacity(&self, demand: Demand, work: &Work, now: Instant) -> Vec<Rated<'_>> {
        let ranks = self.burst_ranks(now, work.settings.on_demand_hosts);
        let active: Vec<_> = self.ordinary(now).collect();
        let occupied: HashSet<_> = active
            .iter()
            .map(|lease| (lease.host.as_str(), lease.worker.as_str()))
            .collect();
        self.reports
            .iter()
            .filter_map(|(host, report)| {
                if self.quarantined(host, WorkerKind::Ordinary, now).is_some() {
                    return None;
                }
                let fresh: Vec<_> = report
                    .fresh(now)
                    .filter(|seen| !demand.burst() || seen.burst())
                    .collect();
                if fresh.is_empty() {
                    return None;
                }
                let burst = fresh.iter().all(|worker| worker.burst());
                let rank = ranks
                    .get(host.as_str())
                    .copied()
                    .unwrap_or(report.host.rank);
                let leased = active
                    .iter()
                    .filter(|lease| &lease.host == host && (!demand.burst() || lease.burst))
                    .count();
                let full = self
                    .room(host, WorkerKind::Ordinary, work.settings.extra_checks, now)
                    .is_some_and(|room| room.refused);
                let free = if full {
                    0
                } else {
                    report
                        .workers
                        .iter()
                        .filter(|(worker, seen)| {
                            seen.available(now, demand)
                                && !occupied.contains(&(host.as_str(), worker.as_str()))
                        })
                        .count()
                };
                let reported = usize::try_from(report.host.leases.unwrap_or(0))
                    .expect("host leases fit usize");
                let slots = if report.host.memory_short == Some(true) {
                    (leased + free)
                        .max(if demand.burst() { 0 } else { reported })
                        .max(usize::from(!demand.ahead))
                } else {
                    leased + free
                };
                (slots > 0).then_some(Rated {
                    host,
                    burst,
                    rank,
                    workers: fresh.len(),
                    slots,
                    leased,
                })
            })
            .collect()
    }

    fn burst_ranks(&self, now: Instant, baseline: usize) -> BTreeMap<&str, u16> {
        let mut order: Vec<_> = self
            .reports
            .iter()
            .filter_map(|(host, report)| {
                if report.host.rank != 0
                    || self.quarantined(host, WorkerKind::Ordinary, now).is_some()
                {
                    return None;
                }
                let workers: Vec<_> = report.fresh(now).collect();
                (!workers.is_empty() && workers.iter().all(|worker| worker.burst()))
                    .then_some((Reverse(workers.len()), host.as_str()))
            })
            .collect();
        order.sort_unstable();
        order
            .into_iter()
            .enumerate()
            .map(|(index, (_, host))| (host, if index < baseline { 0 } else { 2 }))
            .collect()
    }

    fn ordinary(&self, now: Instant) -> impl Iterator<Item = &super::HostedLease> {
        self.leases.values().filter(move |lease| {
            lease.state != LeaseState::Finishing
                && lease.kind == WorkerKind::Ordinary
                && lease.until > now
        })
    }

    fn activity(&mut self, identity: &WorkerIdentity, ahead: bool, starting: bool) {
        let Some(host) = &identity.host else { return };
        let Some(sighting) = self
            .reports
            .get_mut(&host.id)
            .and_then(|report| report.workers.get_mut(&identity.worker))
        else {
            return;
        };
        sighting.ahead |= ahead;
        sighting.at = Instant::now();
        if starting {
            sighting.claims += 1;
        } else {
            sighting.claims = sighting.claims.saturating_sub(1);
        }
    }
}

impl Report {
    fn fresh(&self, now: Instant) -> impl Iterator<Item = &Sighting> {
        self.workers
            .values()
            .filter(move |seen| seen.kind == WorkerKind::Ordinary && now - seen.at < HOST_TTL)
    }
}

impl Sighting {
    fn burst(&self) -> bool {
        self.tiers.contains(&WorkerTier::High)
    }

    fn available(&self, now: Instant, demand: Demand) -> bool {
        self.kind == WorkerKind::Ordinary
            && !self.draining
            && (!demand.ahead || self.ahead)
            && self.tiers.contains(&demand.tier)
            && (!demand.burst() || self.burst())
            && (self.claims > 0 || now - self.at < TURNAROUND)
    }
}

pub(in crate::work) struct ClaimActivity<'a> {
    work: &'a Work,
    identity: &'a WorkerIdentity,
    ahead: bool,
}

impl Drop for ClaimActivity<'_> {
    fn drop(&mut self) {
        let mut hosts = self.work.hosts.lock().expect("host mutex");
        hosts.activity(self.identity, self.ahead, false);
        hosts.observe_worker(&self.work.spans, self.identity);
    }
}

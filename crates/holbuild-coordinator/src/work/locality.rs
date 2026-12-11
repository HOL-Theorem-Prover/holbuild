use std::collections::{HashMap, HashSet};
use std::sync::Mutex;
use std::time::Duration;

use chrono::{DateTime, TimeDelta, Utc};
use holbuild_core::{Publication, WorkerKind, WorkerTier};
use tokio::time::Instant;
use uuid::Uuid;

use super::Work;
use super::hosts::{Hosts, Saver};

const HOLD: TimeDelta = TimeDelta::milliseconds(500);
const PREFIX_CAP: TimeDelta = TimeDelta::seconds(11);
const DEPS_CAP: TimeDelta = TimeDelta::seconds(28);
const MAX_HOLDS: usize = 10_000;
const HOST_KEYS: usize = 2_048;
const HOST_CONTEXT_TTL: TimeDelta = TimeDelta::minutes(30);

#[derive(Default)]
pub(super) struct Locality {
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    savers: HashMap<String, String>,
    deps: HashMap<String, String>,
    host_keys: HashMap<String, HashMap<String, DateTime<Utc>>>,
    refused: HashMap<(Uuid, String), String>,
    publications: HashMap<Uuid, Pending>,
    builds: HashMap<(Uuid, String), BuildHold>,
    held_publications: HashMap<(Uuid, String), DateTime<Utc>>,
}

struct BuildHold {
    theory: String,
    since: DateTime<Utc>,
}

enum BuildOffer {
    Local,
    Publishing(DateTime<Utc>),
}

struct Pending {
    key: String,
    host: String,
    until: DateTime<Utc>,
    cap: TimeDelta,
}

pub(super) struct Check<'a> {
    pub(super) batch: Uuid,
    pub(super) input_key: &'a str,
    pub(super) theory: &'a str,
    pub(super) checkout: Option<&'a str>,
    pub(super) tier: &'a str,
    pub(super) claimable: Option<DateTime<Utc>>,
    pub(super) marked: bool,
}

impl Check<'_> {
    pub(super) fn key(&self) -> String {
        theory_key(self.theory, self.checkout)
    }
}

pub(super) struct Route {
    pub(super) saver: Option<String>,
    hosts: HashSet<String>,
    unavailable: Option<&'static str>,
    prefer_check: bool,
    publication_since: Option<DateTime<Utc>>,
}

impl Route {
    pub(super) fn held(&self) -> bool {
        !self.hosts.is_empty()
    }

    pub(super) fn offers(&self, host: Option<&str>, kind: WorkerKind) -> bool {
        match kind {
            WorkerKind::Ordinary => {
                !self.prefer_check
                    && (self.hosts.is_empty() || host.is_some_and(|host| self.hosts.contains(host)))
            }
            WorkerKind::Check => {
                host.is_some() && self.saver.as_deref() == host && self.unavailable.is_none()
            }
        }
    }

    pub(super) fn dispatch(&self, host: Option<&str>) -> Option<&'static str> {
        let host = host?;
        Some(match self.saver.as_deref() {
            None if self.hosts.contains(host) => "first_placed",
            None => "first_released",
            Some(saver) if saver == host => "on_target",
            Some(_) => self.unavailable.unwrap_or("target_not_waiting"),
        })
    }
}

pub(super) enum ContextUpdate {
    Remember,
    Forget,
    Keep,
}

pub(super) struct Observation<'a> {
    pub(super) batch: Uuid,
    pub(super) key: &'a str,
    pub(super) theory: String,
    pub(super) deps: Option<&'a str>,
    pub(super) host: &'a str,
    pub(super) token: Uuid,
    pub(super) saved: bool,
    pub(super) context: ContextUpdate,
    pub(super) refused: bool,
    pub(super) publication: Publication,
    pub(super) quarantined: bool,
}

impl Work {
    pub(super) fn route(&self, check: &Check<'_>) -> Route {
        let theory = check.key();
        let now = Utc::now();
        let hosts = self.hosts.lock().expect("host mutex");
        let tier = if check.tier == "high" {
            WorkerTier::High
        } else {
            WorkerTier::Standard
        };
        let mut locality = self.locality.state.lock().expect("locality mutex");
        let saver = locality.savers.get(&theory).cloned();
        let mut route = Route {
            saver,
            hosts: HashSet::new(),
            unavailable: None,
            prefer_check: false,
            publication_since: None,
        };
        if !check.marked {
            if self.settings.locality {
                (route.hosts, route.publication_since) =
                    locality.build_holders(check, &theory, &hosts, tier, now);
            }
            return route;
        }
        if let Some(saver) = &route.saver {
            let refused = locality
                .refused
                .get(&(check.batch, check.input_key.to_owned()))
                == Some(saver);
            let availability = if refused {
                Saver::Unavailable("memory_refused")
            } else {
                hosts.saver(saver, tier, self.settings.extra_checks, Instant::now())
            };
            if let Saver::Unavailable(reason) = availability {
                route.unavailable = Some(reason);
            }
            let until = check.claimable.filter(|_| !refused).and_then(|at| {
                let pending = locality.pending_until(&theory, saver, at);
                if pending.is_some_and(|until| until > now) {
                    route.publication_since = Some(at);
                }
                let initial = route.unavailable.is_none().then_some(at + HOLD);
                route.prefer_check = initial.is_some_and(|until| until > now)
                    && matches!(availability, Saver::Waiting);
                pending
                    .into_iter()
                    .chain(initial)
                    .max()
                    .filter(|until| *until > now)
            });
            if let Some(until) = until {
                route.hosts.insert(saver.clone());
                let timestamp = until.timestamp_millis();
                log::trace!(
                    "check held host={saver:?} until_ms={timestamp} batch={}",
                    check.batch
                );
            }
        } else if check.claimable.is_some_and(|at| now < at + HOLD) {
            route.hosts = hosts.first_check_hosts(tier, Instant::now());
        }
        route
    }

    pub(super) fn allows_check(
        &self,
        check: &Check<'_>,
        kind: WorkerKind,
        host: Option<&str>,
    ) -> bool {
        if !check.marked && kind == WorkerKind::Check {
            return false;
        }
        if host.is_none() && !self.hosts.lock().expect("host mutex").has_check_hosts() {
            return kind == WorkerKind::Ordinary;
        }
        let route = self.route(check);
        let allowed = route.offers(host, kind);
        if !allowed
            && kind == WorkerKind::Ordinary
            && let Some(since) = route.publication_since
        {
            self.locality
                .state
                .lock()
                .expect("locality mutex")
                .held_publications
                .entry((check.batch, check.input_key.to_owned()))
                .or_insert(since);
        }
        allowed
    }

    pub(super) fn local_build_level(&self, check: &Check<'_>, host: &str) -> u8 {
        if check.marked && self.hosts.lock().expect("host mutex").has_check_hosts() {
            return 0;
        }
        self.locality
            .state
            .lock()
            .expect("locality mutex")
            .level(host, &check.key())
    }

    pub(super) fn note_locality(&self, mut observation: Observation<'_>) {
        let mut locality = self.locality.state.lock().expect("locality mutex");
        locality.remember_context(&observation);
        if observation.refused {
            locality.refused.insert(
                (observation.batch, observation.key.to_owned()),
                observation.host.to_owned(),
            );
        }
        let mut counts = self
            .telemetry
            .locality
            .lock()
            .expect("locality counters mutex");
        if matches!(observation.context, ContextUpdate::Forget)
            && locality
                .savers
                .get(&observation.theory)
                .is_some_and(|host| host == observation.host)
        {
            locality.savers.remove(&observation.theory);
            let before = locality.publications.len();
            locality.publications.retain(|_, pending| {
                pending.host != observation.host || pending.key != observation.theory
            });
            counts.pending_lost += difference(before, locality.publications.len());
        }
        if observation.saved {
            locality
                .savers
                .insert(observation.theory.clone(), observation.host.to_owned());
            if observation.publication != Publication::Complete {
                counts.pending_registered += 1;
                if observation.quarantined {
                    counts.pending_quarantined += 1;
                    observation.publication = Publication::Complete;
                }
            }
            counts.pending_replaced += locality.replace_publication(observation);
        }
    }

    pub(super) fn receipt(&self, token: Uuid, ok: bool) {
        if self
            .locality
            .state
            .lock()
            .expect("locality mutex")
            .publications
            .remove(&token)
            .is_some()
        {
            let mut counts = self
                .telemetry
                .locality
                .lock()
                .expect("locality counters mutex");
            if ok {
                counts.pending_finished += 1;
            } else {
                counts.pending_failed += 1;
            }
            drop(counts);
            self.changed();
        }
    }

    pub(super) fn prune_locality(&self) {
        let now = Utc::now();
        let mut state = self.locality.state.lock().expect("locality mutex");
        let before = state.publications.len();
        state.publications.retain(|_, pending| pending.until > now);
        state.host_keys.retain(|_, keys| {
            keys.retain(|_, observed| now - *observed < HOST_CONTEXT_TTL);
            !keys.is_empty()
        });
        state.builds.retain(|_, hold| now - hold.since < DEPS_CAP);
        state
            .held_publications
            .retain(|_, since| now - *since < HOST_CONTEXT_TTL);
        self.telemetry
            .locality
            .lock()
            .expect("locality counters mutex")
            .pending_expired += difference(before, state.publications.len());
    }

    pub(super) fn record_local_claim(&self, check: &Check<'_>, host: Option<&str>) -> bool {
        let mut state = self.locality.state.lock().expect("locality mutex");
        let waited = state
            .held_publications
            .remove(&(check.batch, check.input_key.to_owned()));
        let mut counts = self
            .telemetry
            .locality
            .lock()
            .expect("locality counters mutex");
        if let Some(since) = waited {
            counts.pending_held += 1;
            counts.pending_held_ms_total += (Utc::now() - since)
                .num_milliseconds()
                .max(0)
                .unsigned_abs();
        }
        let key = check.key();
        let Some(saver) = state.savers.get(&key) else {
            if host.is_some() {
                counts.last_unknown += 1;
                counts.unheld += 1;
            }
            return false;
        };
        let hit = host == Some(saver);
        if hit {
            counts.last_hit += 1;
            counts.hit_theory += 1;
            if state
                .publications
                .values()
                .any(|entry| entry.host == *saver && entry.key == key)
            {
                counts.pending_hit += 1;
            }
        } else if host.is_some() {
            counts.last_unheld += 1;
        }
        hit
    }

    pub(crate) fn check_changed(&self, key: &str) {
        let saver = self
            .locality
            .state
            .lock()
            .expect("locality mutex")
            .savers
            .get(key)
            .cloned();
        if let Some(host) = saver {
            self.host_changed(&host, false);
        }
    }

    pub(super) fn check_on_host(&self, host: &str) -> bool {
        self.locality
            .state
            .lock()
            .expect("locality mutex")
            .savers
            .values()
            .any(|saver| saver == host)
    }
}

impl State {
    fn level(&self, host: &str, theory: &str) -> u8 {
        let Some(keys) = self.host_keys.get(host) else {
            return 0;
        };
        if keys.contains_key(theory) {
            return if self.savers.get(theory).is_some_and(|saver| saver == host) {
                3
            } else {
                2
            };
        }
        u8::from(
            self.deps
                .get(plain_theory(theory))
                .is_some_and(|deps| keys.contains_key(deps)),
        )
    }

    fn remember_context(&mut self, observation: &Observation<'_>) {
        let plain = plain_theory(&observation.theory);
        if let Some(deps) = observation.deps {
            if !self.deps.contains_key(plain)
                && self.deps.len() >= MAX_HOLDS
                && let Some(old) = self.deps.keys().next().cloned()
            {
                self.deps.remove(&old);
            }
            self.deps.insert(plain.to_owned(), deps.to_owned());
        }
        if matches!(observation.context, ContextUpdate::Keep) {
            return;
        }
        let keys = self
            .host_keys
            .entry(observation.host.to_owned())
            .or_default();
        for key in std::iter::once(&observation.theory).chain(self.deps.get(plain)) {
            if matches!(observation.context, ContextUpdate::Forget) {
                keys.remove(key);
            } else {
                keys.insert(key.clone(), Utc::now());
            }
        }
        while keys.len() > HOST_KEYS {
            let oldest = keys
                .iter()
                .min_by_key(|(_, at)| *at)
                .map(|(key, _)| key.clone());
            if let Some(oldest) = oldest {
                keys.remove(&oldest);
            }
        }
    }

    fn build_holders(
        &mut self,
        check: &Check<'_>,
        theory: &str,
        hosts: &Hosts,
        tier: WorkerTier,
        now: DateTime<Utc>,
    ) -> (HashSet<String>, Option<DateTime<Utc>>) {
        let mut best = 0;
        let mut holders = HashSet::new();
        for host in self.host_keys.keys() {
            let level = self.level(host, theory);
            if level == 0 || level < best || !hosts.holds_build(host, tier, Instant::now()) {
                continue;
            }
            if level > best {
                best = level;
                holders.clear();
            }
            holders.insert(host.clone());
        }
        let mut publication_since = None;
        holders.retain(|host| match self.holds_build(check, theory, host, now) {
            Some(BuildOffer::Publishing(since)) => {
                publication_since = Some(since);
                true
            }
            Some(BuildOffer::Local) => true,
            None => false,
        });
        (holders, publication_since)
    }

    fn holds_build(
        &mut self,
        check: &Check<'_>,
        theory: &str,
        saver: &str,
        now: DateTime<Utc>,
    ) -> Option<BuildOffer> {
        if self.builds.len() >= MAX_HOLDS
            && let Some(oldest) = self
                .builds
                .iter()
                .min_by_key(|(_, hold)| hold.since)
                .map(|(key, _)| key.clone())
        {
            self.builds.remove(&oldest);
        }
        let hold = self
            .builds
            .entry((check.batch, check.tier.to_owned()))
            .or_insert_with(|| BuildHold {
                theory: theory.to_owned(),
                since: now,
            });
        if hold.theory != theory {
            *hold = BuildHold {
                theory: theory.to_owned(),
                since: now,
            };
        }
        let since = hold.since;
        if self
            .pending_until(theory, saver, since)
            .is_some_and(|until| until > now)
        {
            Some(BuildOffer::Publishing(since))
        } else {
            (now < since + HOLD).then_some(BuildOffer::Local)
        }
    }

    fn pending_until(
        &self,
        theory: &str,
        saver: &str,
        since: DateTime<Utc>,
    ) -> Option<DateTime<Utc>> {
        self.publications
            .values()
            .filter(|entry| {
                entry.host == saver
                    && (entry.key == theory
                        || self
                            .deps
                            .get(plain_theory(theory))
                            .is_some_and(|key| *key == entry.key))
            })
            .map(|entry| entry.until.min(since + entry.cap))
            .max()
    }

    fn replace_publication(&mut self, observation: Observation<'_>) -> u64 {
        let before = self.publications.len();
        self.publications
            .retain(|_, entry| entry.key != observation.theory);
        let replaced = difference(before, self.publications.len());
        let next = match observation.publication {
            Publication::Complete => None,
            Publication::Prefix => Some((observation.theory, PREFIX_CAP)),
            Publication::Dependencies => observation.deps.map(|deps| (deps.to_owned(), DEPS_CAP)),
        };
        if let Some((key, cap)) = next {
            self.publications.insert(
                observation.token,
                Pending {
                    key,
                    host: observation.host.to_owned(),
                    until: Utc::now() + cap,
                    cap,
                },
            );
        }
        replaced
    }
}

fn difference(before: usize, after: usize) -> u64 {
    u64::try_from(before - after).expect("publication count fits u64")
}

fn plain_theory(theory: &str) -> &str {
    theory.split_once(' ').map_or(theory, |(plain, _)| plain)
}

pub(crate) fn theory_key(theory: &str, checkout: Option<&str>) -> String {
    checkout.map_or_else(|| theory.to_owned(), |id| format!("{theory} {id}"))
}

pub(super) fn retry_interval(hosted: bool) -> Duration {
    if hosted {
        Duration::from_millis(500)
    } else {
        Duration::from_secs(5)
    }
}

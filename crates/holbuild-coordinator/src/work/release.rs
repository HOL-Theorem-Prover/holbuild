use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::future::{Either, select};
use futures_util::stream::{FuturesUnordered, StreamExt};
use holbuild_core::{CacheClient, CacheNode, CacheRing};
use sqlx::PgConnection;
use tokio::sync::{Notify, OnceCell, Semaphore};
use tokio::task::JoinSet;
use tokio::time::Instant;
use uuid::Uuid;

use crate::batches;

use super::Work;

const RELEASE_BATCHES: usize = 8;

type Finding = Option<bool>;
type Check = Arc<OnceCell<(Instant, Finding)>>;

pub(super) struct Releases {
    cache: Arc<CacheClient>,
    limit: Semaphore,
    checks: Mutex<HashMap<String, Check>>,
    pending: Mutex<BTreeMap<Uuid, PeerResults>>,
    settling: Mutex<HashMap<Uuid, HashSet<String>>>,
    ready: Notify,
}

type PeerResults = BTreeMap<String, Option<String>>;

impl Releases {
    pub(super) fn new(nodes: Vec<CacheNode>) -> Self {
        Self {
            cache: Arc::new(CacheClient::new(
                CacheRing::new(nodes, Vec::new()),
                None,
                None,
            )),
            limit: Semaphore::new(48),
            checks: Mutex::default(),
            pending: Mutex::default(),
            settling: Mutex::default(),
            ready: Notify::new(),
        }
    }

    pub(super) fn forget(&self) {
        self.checks.lock().expect("cache checks mutex").clear();
    }

    pub(super) fn prune(&self) {
        self.checks
            .lock()
            .expect("cache checks mutex")
            .retain(|_, entry| {
                entry.get().is_none_or(|(at, present)| {
                    *present == Some(true) && at.elapsed() < Duration::from_secs(60)
                })
            });
    }

    pub(super) fn settling(&self, batch: Uuid, key: &str) -> bool {
        self.settling
            .lock()
            .expect("peer completion mutex")
            .get(&batch)
            .is_some_and(|keys| keys.contains(key))
    }

    fn take_ready(&self, active: &HashSet<Uuid>) -> BTreeMap<Uuid, PeerResults> {
        let mut pending = self.pending.lock().expect("release queue mutex");
        let next: Vec<_> = pending
            .keys()
            .copied()
            .filter(|batch| !active.contains(batch))
            .take(RELEASE_BATCHES - active.len())
            .collect();
        next.into_iter()
            .filter_map(|batch| pending.remove(&batch).map(|peers| (batch, peers)))
            .collect()
    }

    async fn present(&self, key: &str) -> Finding {
        let read = {
            let mut checks = self.checks.lock().expect("cache checks mutex");
            let check = checks.entry(key.to_owned()).or_default();
            if check.get().is_some_and(|(at, present)| {
                *present != Some(true) || at.elapsed() >= Duration::from_secs(60)
            }) {
                *check = Arc::default();
            }
            Arc::clone(check)
        };
        let (_, finding) = read
            .get_or_init(|| async {
                let _slot = self
                    .limit
                    .acquire()
                    .await
                    .expect("cache semaphore never closes");
                let client = Arc::clone(&self.cache);
                let digest = key.to_owned();
                let finding =
                    tokio::task::spawn_blocking(move || client.action_entry_present(&digest))
                        .await
                        .expect("cache check task");
                (Instant::now(), finding)
            })
            .await;
        *finding
    }
}

impl Work {
    pub(crate) fn start_releases(self: &Arc<Self>) {
        let work = Arc::clone(self);
        tokio::spawn(async move {
            work.release_loop().await;
        });
    }

    pub(super) fn request_release(&self, batch: Uuid) {
        self.releases
            .pending
            .lock()
            .expect("release queue mutex")
            .entry(batch)
            .or_default();
        self.releases.ready.notify_one();
    }

    pub(super) async fn finish_peers(
        &self,
        batch: Uuid,
        key: &str,
        spec: &str,
        log: Option<&str>,
    ) -> Result<(), sqlx::Error> {
        let peers = sqlx::query_file_scalar!("sql/complete/peers.sql", batch, key, spec)
            .fetch_all(&self.db)
            .await?;
        {
            let mut pending = self.releases.pending.lock().expect("release queue mutex");
            let mut settling = self
                .releases
                .settling
                .lock()
                .expect("peer completion mutex");
            for peer in peers {
                settling.entry(peer).or_default().insert(key.to_owned());
                pending
                    .entry(peer)
                    .or_default()
                    .insert(key.to_owned(), log.map(str::to_owned));
            }
        }
        self.releases.ready.notify_one();
        Ok(())
    }

    async fn release_loop(self: Arc<Self>) {
        let mut active = HashSet::new();
        let mut tasks = FuturesUnordered::new();
        loop {
            for (batch, peers) in self.releases.take_ready(&active) {
                active.insert(batch);
                let work = Arc::clone(&self);
                tasks.push(async move { (batch, work.release_batch(batch, peers).await) });
            }
            let notice = self.releases.ready.notified();
            if tasks.is_empty() {
                notice.await;
            } else if let Either::Left((Some((batch, result)), _)) =
                select(tasks.next(), std::pin::pin!(notice)).await
            {
                active.remove(&batch);
                if let Err(error) = result {
                    eprintln!("releasing {batch}: {error}");
                }
            }
        }
    }

    async fn release_batch(
        self: &Arc<Self>,
        batch: Uuid,
        peers: PeerResults,
    ) -> Result<(), sqlx::Error> {
        if !peers.is_empty() {
            let (keys, logs): (Vec<_>, Vec<_>) = peers.into_iter().unzip();
            let result = self.finish_peer_actions(batch, &keys, &logs).await;
            self.end_peer_settlement(batch, &keys);
            result?;
        }
        let candidates = sqlx::query_file!("sql/complete/releasable.sql", batch)
            .fetch_all(&self.db)
            .await?;
        let cache_keys: HashSet<_> = candidates
            .iter()
            .flat_map(|action| action.cache_keys.iter().cloned())
            .collect();
        let findings = self.check_cache(cache_keys).await;
        let mut ready = Vec::new();
        let mut evicted = HashSet::new();
        for action in candidates {
            if action
                .cache_keys
                .iter()
                .all(|key| findings[key] == Some(true))
            {
                ready.push(action.input_key);
            }
            evicted.extend(
                action
                    .parent_keys
                    .into_iter()
                    .zip(action.cache_keys)
                    .filter_map(|(parent, ac)| (findings[&ac] == Some(false)).then_some(parent)),
            );
        }
        if ready.is_empty() && evicted.is_empty() {
            return Ok(());
        }
        let mut db = self.db.begin().await?;
        if batches::lock(&mut db, batch).await?.as_deref() != Some("running") {
            return Ok(());
        }
        make_ready(&mut db, batch, &ready).await?;
        let mut requeued = false;
        for parent in evicted {
            requeued |= self.requeue_evicted(&mut db, batch, &parent).await?;
        }
        db.commit().await?;
        if requeued {
            self.request_release(batch);
        }
        self.watches.changed(batch);
        self.changed();
        Ok(())
    }

    async fn check_cache(self: &Arc<Self>, keys: HashSet<String>) -> HashMap<String, Finding> {
        let mut checks = JoinSet::new();
        for key in keys {
            let work = Arc::clone(self);
            checks.spawn(async move {
                let finding = work.releases.present(&key).await;
                (key, finding)
            });
        }
        checks.join_all().await.into_iter().collect()
    }

    fn end_peer_settlement(&self, batch: Uuid, keys: &[String]) {
        let mut settling = self
            .releases
            .settling
            .lock()
            .expect("peer completion mutex");
        if let Some(active) = settling.get_mut(&batch) {
            for key in keys {
                active.remove(key);
            }
            if active.is_empty() {
                settling.remove(&batch);
            }
        }
    }

    async fn finish_peer_actions(
        &self,
        batch: Uuid,
        keys: &[String],
        logs: &[Option<String>],
    ) -> Result<(), sqlx::Error> {
        let mut db = self.db.begin().await?;
        if batches::lock(&mut db, batch).await?.as_deref() == Some("running") {
            Self::mark_peers_ready(&mut db, batch, keys, logs).await?;
        }
        db.commit().await?;
        self.watches.changed(batch);
        Ok(())
    }

    async fn mark_peers_ready(
        db: &mut PgConnection,
        batch: Uuid,
        keys: &[String],
        logs: &[Option<String>],
    ) -> Result<(), sqlx::Error> {
        let done = sqlx::query_file_scalar!(
            "sql/complete/finish_peers.sql",
            batch,
            keys,
            logs as &[Option<String>]
        )
        .fetch_all(&mut *db)
        .await?;
        if !done.is_empty() {
            batches::queue_events(db, batch, "finished_by_peer", "done", &done).await?;
            sqlx::query_file!("sql/complete/refresh_children.sql", batch, &done)
                .execute(&mut *db)
                .await?;
            sqlx::query_file!("sql/complete/finish_batch.sql", batch)
                .execute(&mut *db)
                .await?;
        }
        Ok(())
    }

    async fn requeue_evicted(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
    ) -> Result<bool, sqlx::Error> {
        let parent = sqlx::query_file!("sql/complete/requeue_parent.sql", batch, key)
            .fetch_optional(&mut *db)
            .await?;
        let Some(parent) = parent else {
            return Ok(false);
        };
        if parent.attempts >= self.settings.max_attempts {
            let reason = format!(
                "resubmit: {} (theory {key}) is not in the cache after it built",
                parent.theory
            );
            self.fail_action(db, batch, key, "build", true, &reason)
                .await?;
            return Ok(false);
        }
        self.recheck_dependencies(db, batch, key).await?;
        Ok(true)
    }

    pub(super) async fn requeue(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
    ) -> Result<(), sqlx::Error> {
        sqlx::query_file!("sql/complete/requeue_parent.sql", batch, key)
            .fetch_optional(&mut *db)
            .await?;
        self.recheck_dependencies(db, batch, key).await
    }

    async fn recheck_dependencies(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
    ) -> Result<(), sqlx::Error> {
        self.revoke_ahead(db, batch, key).await?;
        sqlx::query_file!("sql/complete/refresh_action.sql", batch, key)
            .execute(&mut *db)
            .await?;
        sqlx::query_file!(
            "sql/complete/refresh_children.sql",
            batch,
            &[key.to_owned()]
        )
        .execute(&mut *db)
        .await?;
        batches::queue_events(db, batch, "parent_requeued", "waiting", &[key.to_owned()]).await
    }
}

async fn make_ready(
    db: &mut PgConnection,
    batch: Uuid,
    ready: &[String],
) -> Result<(), sqlx::Error> {
    if !ready.is_empty() {
        let keys = sqlx::query_file_scalar!("sql/complete/make_ready.sql", batch, ready)
            .fetch_all(&mut *db)
            .await?;
        batches::queue_events(db, batch, "ready", "ready", &keys).await?;
    }
    Ok(())
}

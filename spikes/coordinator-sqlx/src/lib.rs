use sqlx::{Error, PgConnection, types::Uuid};

include!(concat!(env!("OUT_DIR"), "/queries.rs"));

pub async fn claim_candidates(
    db: &mut PgConnection,
    classes: &[String],
    run_slots: i64,
    tiers: &[String],
) -> Result<usize, Error> {
    Ok(claim_candidates!(classes, run_slots, tiers)
        .fetch_all(db)
        .await?
        .len())
}

pub async fn claim_action(
    db: &mut PgConnection,
    batch_id: Uuid,
    class: &str,
    tier: &str,
    taken: &[String],
) -> Result<bool, Error> {
    Ok(claim_action!(batch_id, class, tier, taken)
        .fetch_optional(db)
        .await?
        .is_some())
}

pub async fn ahead_candidates(
    db: &mut PgConnection,
    outlined: &[Uuid],
    depth: Option<i32>,
) -> Result<usize, Error> {
    Ok(ahead_candidates!(outlined, depth)
        .fetch_all(db)
        .await?
        .len())
}

pub struct AheadClaim<'a> {
    pub outlined: &'a [Uuid],
    pub batch_id: Uuid,
    pub keys: &'a [String],
    pub depth: Option<i32>,
    pub tier: &'a str,
    pub taken: &'a [String],
    pub outlined_only: bool,
}

impl AheadClaim<'_> {
    pub async fn claim(&self, db: &mut PgConnection) -> Result<bool, Error> {
        Ok(claim_ahead_action!(
            self.outlined,
            self.batch_id,
            self.keys,
            self.depth,
            self.tier,
            self.taken,
            self.outlined_only
        )
        .fetch_optional(db)
        .await?
        .is_some())
    }
}

pub async fn ahead_parents(
    db: &mut PgConnection,
    outlined: &[Uuid],
    batch_id: Uuid,
    keys: &[String],
    depth: Option<i32>,
) -> Result<usize, Error> {
    Ok(ahead_parents!(outlined, batch_id, keys, depth)
        .fetch_all(db)
        .await?
        .len())
}

pub async fn action_interruptions(
    db: &mut PgConnection,
    keys: &[String],
    batch_id: Uuid,
) -> Result<Vec<i32>, Error> {
    actions_of_keys!(keys, batch_id)
        .map(|row| row.interruptions)
        .fetch_all(db)
        .await
}

pub async fn changed_interruptions(
    db: &mut PgConnection,
    batch_id: Uuid,
    since: &str,
) -> Result<Vec<i32>, Error> {
    changed_actions!(batch_id, since)
        .map(|row| row.interruptions)
        .fetch_all(db)
        .await
}

pub async fn refresh_children(
    db: &mut PgConnection,
    batch_id: Uuid,
    keys: &[String],
) -> Result<u64, Error> {
    Ok(refresh_children!(batch_id, keys)
        .execute(db)
        .await?
        .rows_affected())
}

pub async fn refresh_requeued_children(
    db: &mut PgConnection,
    batch_id: Uuid,
    keys: &[String],
) -> Result<usize, Error> {
    Ok(refresh_requeued_children!(batch_id, keys)
        .fetch_all(db)
        .await?
        .len())
}

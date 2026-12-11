use std::fmt::Write as _;
use std::{env, fs, io, path::PathBuf};

macro_rules! sql {
    ($path:literal $(, $name:ident = $value:expr)* $(,)?) => {
        format!(include_str!(concat!("sql/", $path, ".sql")) $(, $name = $value)*)
    };
}

fn main() -> io::Result<()> {
    println!("cargo:rerun-if-changed=sql");
    println!("cargo:rerun-if-changed=migrations");
    println!("cargo:rerun-if-env-changed=DATABASE_URL");
    println!("cargo:rerun-if-env-changed=SQLX_OFFLINE");
    println!("cargo:rerun-if-env-changed=SQLX_OFFLINE_DIR");
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo sets OUT_DIR"));
    let action_columns = include_str!("sql/fragments/action_columns.sql").trim();
    let queries = [
        (
            "actions_of_keys",
            sql!("actions_of_keys", action_columns = action_columns),
        ),
        (
            "changed_actions",
            sql!("changed_actions", action_columns = action_columns),
        ),
    ];
    let mut macros = String::new();
    for (name, query) in queries.into_iter().chain(claim_queries()) {
        fs::write(out.join(format!("{name}.sql")), &query)?;
        writeln!(
            macros,
            "macro_rules! {name} {{ ($row:path, $($bind:expr),+ $(,)?) => {{ sqlx::query_as!($row, {query:?}, $($bind),+) }}; }}"
        )
        .expect("formatting into String cannot fail");
    }
    fs::write(out.join("queries.rs"), macros)
}

fn claim_queries() -> [(&'static str, String); 9] {
    let leased_specs = include_str!("sql/fragments/leased_specs.sql").trim();
    let claimable_candidates = sql!("fragments/claimable_time", a = "candidates");
    let claimable_locked = sql!("fragments/claimable_time", a = "locked_action");
    let outlined_leases = include_str!("sql/fragments/outlined_leases.sql").trim();
    let edge_parent = sql!("fragments/outlined_parent", batch = "e.batch_id");
    let waiting_ahead = sql!(
        "fragments/waiting_ahead",
        w = "w",
        outlined_parent = edge_parent.trim(),
        outlined_leases = outlined_leases
    );
    let ahead_walk = ahead_walk();
    let counts = |counts: &str| {
        sql!(
            "queue/counts",
            outlined_leases = outlined_leases,
            counts = counts,
            leased_specs = leased_specs
        )
    };
    [
        (
            "count_unfinished",
            counts(sql!("queue/unfinished", waiting_ahead = waiting_ahead.trim()).trim()),
        ),
        (
            "count_active",
            counts(sql!("queue/active", waiting_ahead = waiting_ahead.trim()).trim()),
        ),
        (
            "ahead_candidates",
            sql!(
                "ahead_candidates",
                outlined_leases = outlined_leases,
                waiting_ahead = waiting_ahead.trim(),
                leased_specs = leased_specs
            ),
        ),
        (
            "claim_ahead_action",
            sql!(
                "claim_ahead_action",
                ahead_walk = ahead_walk.trim(),
                leased_specs = leased_specs
            ),
        ),
        (
            "ahead_parents",
            sql!("ahead_parents", ahead_walk = ahead_walk.trim()),
        ),
        (
            "count_waiting_ahead",
            sql!(
                "count_waiting_ahead",
                outlined_leases = outlined_leases,
                waiting_ahead = waiting_ahead.trim()
            ),
        ),
        (
            "claim_candidates",
            sql!(
                "claim_candidates",
                leased_specs = leased_specs,
                claimable_time = claimable_candidates.trim()
            ),
        ),
        (
            "claim_action",
            sql!(
                "claim_action",
                leased_specs = leased_specs,
                claimable_time = claimable_locked.trim()
            ),
        ),
        (
            "ready_build",
            sql!("ready_build", leased_specs = leased_specs),
        ),
    ]
}

fn ahead_walk() -> String {
    let root_parent = sql!("fragments/outlined_parent", batch = "k.batch_id");
    let walk_parent = sql!("fragments/outlined_parent", batch = "w.batch_id");
    sql!(
        "fragments/ahead_walk",
        outlined_k = root_parent.trim(),
        outlined_w = walk_parent.trim()
    )
}

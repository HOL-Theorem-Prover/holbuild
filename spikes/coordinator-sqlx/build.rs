use std::{env, fs, io, path::PathBuf};

macro_rules! sql {
    ($path:literal $(, $name:ident = $value:expr)* $(,)?) => {
        format!(include_str!(concat!("sql/", $path, ".sql")) $(, $name = $value)*)
    };
}

fn main() -> io::Result<()> {
    println!("cargo:rerun-if-changed=sql");
    println!("cargo:rerun-if-env-changed=DATABASE_URL");
    println!("cargo:rerun-if-env-changed=SQLX_OFFLINE");
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo sets OUT_DIR"));
    let leased_specs = include_str!("sql/fragments/leased_specs.sql").trim();
    let action_columns = include_str!("sql/fragments/action_columns.sql").trim();
    let refresh_children = include_str!("sql/fragments/refresh_children.sql").trim();
    let outlined_leases = include_str!("sql/fragments/outlined_leases.sql").trim();
    let edge_parent = sql!("fragments/outlined_parent", batch = "e.batch_id");
    let waiting_ahead = sql!(
        "fragments/waiting_ahead",
        w = "w",
        outlined_leases = outlined_leases,
        outlined_parent = edge_parent.trim(),
    );
    let root_parent = sql!("fragments/outlined_parent", batch = "k.batch_id");
    let walk_parent = sql!("fragments/outlined_parent", batch = "w.batch_id");
    let ahead_walk = sql!(
        "fragments/ahead_walk",
        outlined_k = root_parent.trim(),
        outlined_w = walk_parent.trim(),
    );
    let claimable_candidates = sql!("fragments/claimable_time", a = "candidates");
    let claimable_locked = sql!("fragments/claimable_time", a = "locked_action");
    let queries = [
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
            "actions_of_keys",
            sql!("actions_of_keys", action_columns = action_columns),
        ),
        (
            "changed_actions",
            sql!("changed_actions", action_columns = action_columns),
        ),
        ("refresh_children", format!("{refresh_children}\n")),
        (
            "refresh_requeued_children",
            sql!(
                "refresh_requeued_children",
                refresh_children = refresh_children
            ),
        ),
    ];

    let mut macros = String::new();
    for (name, query) in queries {
        fs::write(out.join(format!("{name}.sql")), &query)?;
        macros.push_str(&format!(
            "macro_rules! {name} {{ ($($bind:expr),+ $(,)?) => {{ sqlx::query!({query:?}, $($bind),+) }}; }}\n"
        ));
    }
    fs::write(out.join("queries.rs"), macros)
}

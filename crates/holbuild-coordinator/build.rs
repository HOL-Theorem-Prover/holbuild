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
    for (name, query) in queries {
        writeln!(
            macros,
            "macro_rules! {name} {{ ($row:path, $($bind:expr),+ $(,)?) => {{ sqlx::query_as!($row, {query:?}, $($bind),+) }}; }}"
        )
        .expect("formatting into String cannot fail");
    }
    fs::write(out.join("queries.rs"), macros)
}

# Coordinator SQLx spike

This standalone crate checks a sample of the coordinator's PostgreSQL
queries against the existing Alembic schema. It does not replace the
Python coordinator or change the schema. The Rust functions exercise
SQLx's bind and result types. They are not coordinator endpoints.

The SQL in `sql/` keeps the PostgreSQL 17 planner fences and lock
clauses from the Python implementation. Shared expressions live in
`sql/fragments/`. `build.rs` assembles them using Rust's built-in
formatting and ordinary SQL literals in `OUT_DIR`. The only substitutions
are fixed fragments and aliases, while request values remain bound to
`$1`, `$2`, and so on. The crate uses plain SQLx macros and adds no
templating dependency. A complete, uncomposed statement in a production
port can use `query_file!` directly against a checked-in SQL file.

## Compile and check metadata

With a disposable PostgreSQL 17 cluster on loopback, migrate its scratch
database using `uv run --frozen alembic upgrade head` in `remote-exec/`.
Set `REMOTE_EXEC_DATABASE_URL` to that database's
`postgresql+asyncpg://` URL for the migration. From this crate directory
set `DATABASE_URL` to the same database using `postgresql://` and run:

```sh
cargo install sqlx-cli --version 0.9.1 --locked --no-default-features --features postgres
SQLX_OFFLINE=false cargo check --locked
SQLX_OFFLINE=false cargo sqlx prepare -- --locked
SQLX_OFFLINE=false cargo sqlx prepare --check -- --locked
```

With the database stopped, the checked-in query metadata is enough:

```sh
env -u DATABASE_URL SQLX_OFFLINE=true cargo check --locked --all-targets
env -u DATABASE_URL SQLX_OFFLINE=true cargo clippy --locked --all-targets -- -D warnings
```

An offline build checks Rust against the cached descriptions. It does not
check the descriptions against a changed schema. Use the live metadata
check after query or migration changes. To verify the type-drift check,
point `DATABASE_URL` at a **separate disposable copy** of the migrated
database and run this DDL there before repeating the live `cargo check`:

```sql
ALTER TABLE actions ALTER COLUMN interruptions TYPE bigint;
```

Both consumers of the shared action projection require `i32`. The live
check fails on both with `E0308`. Anonymous SQLx result records alone
would infer the new type. A named row type or an explicit Rust consumer
type gives the compiler a contract to check.

## Compare plans and row budgets

Run `cargo check --locked --message-format=json` and take `out_dir` from
this crate's `build-script-executed` message. It holds the SQL that went
into the macros. From `remote-exec/`, set `REMOTE_EXEC_TEST_DATABASE_URL`
to a database-creating role on the disposable cluster, then run:

```sh
PYTHONPATH=.:tests uv run --frozen python ../spikes/coordinator-sqlx/compare_plans.py "$out_dir"
uv run --frozen pytest -q tests/test_queries.py
```

The comparator reuses the Alembic fixture, populated fleet, test binds
and row accounting from the Python suite. It compares PostgreSQL's entire
analyzed plan JSON with timing off and each execution rolled back. It
also compares generic plan JSON without executing it. Both comparisons
run with default planner settings and with hash and merge joins disabled.

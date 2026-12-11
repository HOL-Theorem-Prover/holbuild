use std::io;

use sqlx::migrate::{Migrate, MigrateError, Migration, Migrator};
use sqlx::{Connection, Executor, PgConnection};

const TRACKING_TABLE: &str = "_sqlx_migrations";
const BASELINE: i64 = 19;
const SUMMARY_INDEXES: i64 = 20;
static MIGRATIONS: Migrator = sqlx::migrate!();

pub(crate) enum Command<'a> {
    Upgrade,
    Heads,
    Show(&'a str),
    Downgrade,
}

impl Command<'_> {
    pub(crate) async fn run(self) -> Result<(), Box<dyn std::error::Error>> {
        match self {
            Self::Heads => println!("{SUMMARY_INDEXES:04} (head)"),
            Self::Show(revision) => show(revision)?,
            Self::Upgrade => change(true).await?,
            Self::Downgrade => change(false).await?,
        }
        Ok(())
    }
}

fn show(revision: &str) -> io::Result<()> {
    let migration = MIGRATIONS
        .iter()
        .filter(|migration| !migration.migration_type.is_down_migration())
        .find(|migration| {
            revision == format!("{:04}", migration.version)
                || (revision == "head" && migration.version == SUMMARY_INDEXES)
        })
        .ok_or_else(|| io::Error::other(format!("unknown migration revision {revision}")))?;
    let head = if migration.version == SUMMARY_INDEXES {
        " (head)"
    } else {
        ""
    };
    println!("Rev: {:04}{head}", migration.version);
    if migration.version == SUMMARY_INDEXES {
        println!("Parent: {BASELINE:04}");
    }
    println!("{}", migration.description);
    Ok(())
}

pub(crate) fn database_url() -> Result<String, std::env::VarError> {
    let url = std::env::var("REMOTE_EXEC_DATABASE_URL")?;
    match url.strip_prefix("postgresql+asyncpg://") {
        Some(rest) => Ok(format!("postgresql://{rest}")),
        None => Ok(url),
    }
}

async fn change(up: bool) -> Result<(), Box<dyn std::error::Error>> {
    let mut db = PgConnection::connect(&database_url()?).await?;
    db.lock().await?;
    adopt(&mut db).await?;
    if up {
        upgrade(&mut db).await?;
    } else {
        downgrade(&mut db).await?;
    }
    db.close().await?;
    Ok(())
}

async fn adopt(db: &mut PgConnection) -> Result<(), Box<dyn std::error::Error>> {
    let mut tx = db.begin().await?;
    tx.ensure_migrations_table(TRACKING_TABLE).await?;
    if !tx.list_applied_migrations(TRACKING_TABLE).await?.is_empty() {
        tx.commit().await?;
        return Ok(());
    }
    let has_alembic: bool =
        sqlx::query_scalar("SELECT to_regclass('public.remote_exec_alembic_version') IS NOT NULL")
            .fetch_one(&mut *tx)
            .await?;
    if has_alembic {
        let versions: Vec<String> = sqlx::query_scalar(
            "SELECT version_num FROM public.remote_exec_alembic_version ORDER BY version_num",
        )
        .fetch_all(&mut *tx)
        .await?;
        if versions != ["0020"] {
            let revision = if versions.is_empty() {
                "<empty>".to_owned()
            } else {
                versions.join(", ")
            };
            return Err(io::Error::other(format!(
                "unsupported Alembic revision {revision}; expected 0020"
            ))
            .into());
        }
        MIGRATIONS.skip(&mut *tx, Some(SUMMARY_INDEXES)).await?;
    }
    tx.commit().await?;
    Ok(())
}

async fn upgrade(db: &mut PgConnection) -> Result<(), MigrateError> {
    MIGRATIONS.run_to(BASELINE, &mut *db).await?;
    if db
        .list_applied_migrations(TRACKING_TABLE)
        .await?
        .iter()
        .all(|migration| migration.version != SUMMARY_INDEXES)
    {
        run_index_statements(db, false).await?;
        let mut tx = db.begin().await?;
        write_alembic_revision(&mut tx, "0020").await?;
        MIGRATIONS.skip(&mut *tx, Some(SUMMARY_INDEXES)).await?;
        tx.commit().await?;
    }
    MIGRATIONS.run(db).await
}

async fn downgrade(db: &mut PgConnection) -> Result<(), MigrateError> {
    MIGRATIONS.run_to(BASELINE, &mut *db).await?;
    run_index_statements(db, true).await?;
    let mut tx = db.begin().await?;
    write_alembic_revision(&mut tx, "0019").await?;
    sqlx::query("DELETE FROM _sqlx_migrations WHERE version = $1")
        .bind(SUMMARY_INDEXES)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(())
}

async fn run_index_statements(db: &mut PgConnection, down: bool) -> Result<(), MigrateError> {
    let migration = MIGRATIONS
        .iter()
        .find(|migration| {
            migration.version == SUMMARY_INDEXES
                && migration.migration_type.is_down_migration() == down
        })
        .expect("embedded index migration");
    for statement in index_statements(migration) {
        db.execute(sqlx::AssertSqlSafe(statement))
            .await
            .map_err(|error| MigrateError::ExecuteMigration(error, migration.version))?;
    }
    Ok(())
}

fn index_statements(migration: &Migration) -> impl Iterator<Item = &str> {
    // PostgreSQL puts multiple statements in one query message in an implicit transaction.
    migration
        .sql
        .as_str()
        .strip_prefix("-- no-transaction\n")
        .expect("index migration must run outside a transaction")
        .split(';')
        .map(str::trim)
        .filter(|statement| !statement.is_empty())
}

async fn write_alembic_revision(db: &mut PgConnection, version: &str) -> Result<(), sqlx::Error> {
    sqlx::query("UPDATE public.remote_exec_alembic_version SET version_num = $1")
        .bind(version)
        .execute(db)
        .await?;
    Ok(())
}

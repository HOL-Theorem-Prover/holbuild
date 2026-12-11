#!/usr/bin/env bash
# Run with an isolated PG17 instance and REMOTE_EXEC_TEST_DATABASE_URL set.
set -euo pipefail

bin=$(realpath "${1:?coordinator binary}")
remote_exec=$(cd "$(dirname "$0")/../../../remote-exec" && pwd)
db_server="${REMOTE_EXEC_TEST_DATABASE_URL%/*}"
db_server="${db_server/postgresql+asyncpg:/postgresql:}"
psql_query() { psql -X -v ON_ERROR_STOP=1 -At "$db_server/$1" -c "$2"; }
coordinator() (
    local db=$1
    shift
    REMOTE_EXEC_DATABASE_URL="$db_server/$db" "$bin" "$@"
)
alembic() (
    cd "$remote_exec"
    REMOTE_EXEC_DATABASE_URL="${db_server/postgresql:/postgresql+asyncpg:}/$1" uv run --frozen alembic upgrade "$2"
)
expect() {
    if [[ $1 != "$2" ]]; then
        printf 'Expected %s, got %s\n' "$2" "$1" >&2
        return 1
    fi
}

tmp=$(mktemp -d)
mkdir "$tmp/lock"
for db in adopted old fresh; do
    createdb --maintenance-db="$db_server/postgres" "holbuild_migration_${db}_$$"
done
adopted=holbuild_migration_adopted_$$
old=holbuild_migration_old_$$
fresh=holbuild_migration_fresh_$$
cleanup() {
    for db in "$adopted" "$old" "$fresh"; do
        dropdb --if-exists --force --maintenance-db="$db_server/postgres" "$db"
    done
    rm -d "$tmp/lock"
    rm -f "$tmp/refusal" "$tmp/interrupted"
    rmdir "$tmp"
}
trap cleanup EXIT

alembic "$adopted" 0020
index_oid="SELECT 'attempts_room_resume_at'::regclass::oid"
before=$(psql_query "$adopted" "$index_oid")
coordinator "$adopted" migrate
expect "$(psql_query "$adopted" "$index_oid")" "$before"
expect "$(psql_query "$adopted" 'SELECT string_agg(version::text, chr(44) ORDER BY version) FROM _sqlx_migrations WHERE success')" '19,20'
echo 'Alembic 0020 adopted without rebuilding its index'

alembic "$old" 0019
if coordinator "$old" migrate >"$tmp/refusal" 2>&1; then
    echo 'Migration unexpectedly accepted Alembic 0019' >&2
    exit 1
fi
rg -q 'unsupported Alembic revision 0019' "$tmp/refusal"
expect "$(psql_query "$old" "SELECT to_regclass('_sqlx_migrations') IS NULL")" t
echo 'Alembic 0019 refused without creating the SQLx tracker'

expect "$("$bin" heads)" '0020 (head)'
"$bin" show 0020 | rg -q '^Parent: 0019$'
coordinator "$fresh" migrate
expect "$(psql_query "$fresh" 'SELECT version_num FROM remote_exec_alembic_version')" 0020
expect "$(psql_query "$fresh" 'SELECT count(*) FROM _sqlx_migrations WHERE success')" 2
expect "$(psql_query "$fresh" "SELECT indisvalid FROM pg_index WHERE indexrelid = 'attempts_room_resume_at'::regclass")" t
echo 'Fresh database migrated and CLI reports its head'

coordinator "$fresh" downgrade 0019
expect "$(psql_query "$fresh" 'SELECT version_num FROM remote_exec_alembic_version')" 0019
expect "$(psql_query "$fresh" 'SELECT version FROM _sqlx_migrations')" 19
expect "$(psql_query "$fresh" "SELECT to_regclass('attempts_room_resume_at') IS NULL")" t
echo 'Downgrade removed the indexes and kept the baseline'

# An existing writer pins the first concurrent build after it registers an invalid index.
coproc BLOCKER {
    psql -X -v ON_ERROR_STOP=1 -At "$db_server/$fresh"
}
printf 'BEGIN;\nLOCK TABLE attempts IN ROW EXCLUSIVE MODE;\n\\echo locked\n' >&"${BLOCKER[1]}"
while read -r -t 10 line <&"${BLOCKER[0]}"; do
    if [[ $line == locked ]]; then break; fi
done
expect "${line:-}" locked

coordinator "$fresh" migrate >"$tmp/interrupted" 2>&1 &
migrator_pid=$!
index_pid=''
for ((poll=0; poll<200; poll++)); do
    index_pid=$(psql_query "$fresh" "SELECT pid FROM pg_stat_progress_create_index WHERE phase = 'waiting for writers before build'")
    if [[ -n $index_pid ]]; then break; fi
    sleep 0.05
done
test -n "$index_pid"
expect "$(psql_query "$fresh" "SELECT pg_cancel_backend($index_pid)")" t
if wait "$migrator_pid"; then
    echo 'Interrupted index build unexpectedly succeeded' >&2
    exit 1
fi
rg -q 'canceling statement due to user request' "$tmp/interrupted"
expect "$(psql_query "$fresh" "SELECT indisvalid FROM pg_index WHERE indexrelid = 'attempts_room_resume_at'::regclass")" f
expect "$(psql_query "$fresh" 'SELECT version FROM _sqlx_migrations')" 19
printf 'ROLLBACK;\n\\q\n' >&"${BLOCKER[1]}"
wait "$BLOCKER_PID"
coordinator "$fresh" migrate
expect "$(psql_query "$fresh" "SELECT indisvalid FROM pg_index WHERE indexrelid = 'attempts_room_resume_at'::regclass")" t
expect "$(psql_query "$fresh" 'SELECT version_num FROM remote_exec_alembic_version')" 0020
echo 'An interrupted concurrent index build was repaired on retry'

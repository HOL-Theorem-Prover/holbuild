"""Separate unfinished batch probes from active action counts.

Revision ID: 0024
Revises: 0023
"""

import sqlalchemy as sa
from alembic import op

revision = "0024"
down_revision = "0023"
branch_labels = None
depends_on = None

_OLD_UNFINISHED = "actions_unfinished"
_OLD_BY_BATCH = "actions_batch_unfinished"
_UNFINISHED_BY_BATCH = "actions_unfinished_by_batch"
_ACTIVE = "actions_active"
_ACTIVE_STATES = ("ready", "running")
_UNFINISHED_STATES = ("waiting", *_ACTIVE_STATES)
_BATCH_KEYS = ["batch_id", "input_key"]
_WORK_KEYS = ["state", "tier", "class"]


def _drop_index(name: str) -> None:
    with op.get_context().autocommit_block():
        op.drop_index(name, if_exists=True, postgresql_concurrently=True)


def _ensure_index(
    name: str,
    keys: list[str],
    states: tuple[str, ...],
    *,
    include: list[str] | None = None,
) -> None:
    indexes = sa.table("pg_index", sa.column("indexrelid"), sa.column("indisvalid", sa.Boolean))
    valid = op.get_bind().scalar(
        sa.select(indexes.c.indisvalid).where(indexes.c.indexrelid == sa.func.to_regclass(name))
    )
    if valid:
        return
    if valid is False:
        _drop_index(name)
    with op.get_context().autocommit_block():
        op.create_index(
            name,
            "actions",
            keys,
            postgresql_include=include,
            postgresql_where=sa.column("state").in_(states),
            postgresql_concurrently=True,
        )


def upgrade() -> None:
    _ensure_index(_UNFINISHED_BY_BATCH, _BATCH_KEYS, _UNFINISHED_STATES, include=_WORK_KEYS)
    _ensure_index(_ACTIVE, _WORK_KEYS, _ACTIVE_STATES)
    _drop_index(_OLD_UNFINISHED)
    _drop_index(_OLD_BY_BATCH)


def downgrade() -> None:
    _ensure_index(_OLD_UNFINISHED, _WORK_KEYS, _UNFINISHED_STATES)
    _ensure_index(_OLD_BY_BATCH, _BATCH_KEYS, _UNFINISHED_STATES)
    _drop_index(_ACTIVE)
    _drop_index(_UNFINISHED_BY_BATCH)

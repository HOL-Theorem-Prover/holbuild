"""Keep action-key lookups out of the change-feed index.

Revision ID: 0022
Revises: 0021
"""

import sqlalchemy as sa
from alembic import op

revision = "0022"
down_revision = "0021"
branch_labels = None
depends_on = None

_OLD = "actions_changed"
_NEW = "actions_changes_by_batch"


def _replace_index(source: str, target: str, *, predicate: sa.ColumnElement[bool] | None = None) -> None:
    with op.get_context().autocommit_block():
        indexes = sa.table("pg_index", sa.column("indexrelid"), sa.column("indisvalid", sa.Boolean))
        valid = op.get_bind().scalar(
            sa.select(indexes.c.indisvalid).where(indexes.c.indexrelid == sa.func.to_regclass(target))
        )
        # A cancelled build can leave an invalid index. A valid one survived a later failure.
        if valid is False:
            op.drop_index(target, postgresql_concurrently=True)
        if not valid:
            op.create_index(
                target,
                "actions",
                ["batch_id", "changed_xid"],
                postgresql_concurrently=True,
                postgresql_where=predicate,
            )
        op.drop_index(source, if_exists=True, postgresql_concurrently=True)


def upgrade() -> None:
    # The feed's xid comparison implies this predicate. Foreign-key probes on (batch_id, input_key) do not.
    _replace_index(_OLD, _NEW, predicate=sa.column("changed_xid").is_not(None))


def downgrade() -> None:
    _replace_index(_NEW, _OLD)

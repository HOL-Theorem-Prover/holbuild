"""Index producer run actions by input key across all states.

Revision ID: 0025
Revises: 0024
"""

import sqlalchemy as sa
from alembic import op

revision = "0025"
down_revision = "0024"
branch_labels = None
depends_on = None

_INDEX = "actions_run_by_key"


def upgrade() -> None:
    with op.get_context().autocommit_block():
        indexes = sa.table("pg_index", sa.column("indexrelid"), sa.column("indisvalid", sa.Boolean))
        valid = op.get_bind().scalar(
            sa.select(indexes.c.indisvalid).where(indexes.c.indexrelid == sa.func.to_regclass(_INDEX))
        )
        # An interrupted build can leave an invalid index. A failed stamp can leave a valid one.
        if valid is False:
            op.drop_index(_INDEX, postgresql_concurrently=True)
        if not valid:
            op.create_index(
                _INDEX,
                "actions",
                ["input_key", "batch_id"],
                postgresql_concurrently=True,
                postgresql_where=sa.column("class") == "run",
            )


def downgrade() -> None:
    with op.get_context().autocommit_block():
        op.drop_index(_INDEX, if_exists=True, postgresql_concurrently=True)

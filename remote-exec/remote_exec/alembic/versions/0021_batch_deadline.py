"""Add optional batch deadline storage.

Revision ID: 0021
Revises: 0020
"""

import sqlalchemy as sa
from alembic import op

revision = "0021"
down_revision = "0020"
branch_labels = None
depends_on = None

# Yield to serving transactions that hold actions and still need to read batches.
LOCK_BATCHES = """
DO $$
BEGIN
    SET LOCAL lock_timeout = '100ms';
    FOR attempt IN 1..3000 LOOP
        BEGIN
            LOCK TABLE batches IN ACCESS EXCLUSIVE MODE;
            RETURN;
        EXCEPTION WHEN lock_not_available THEN
        END;
    END LOOP;
    RAISE EXCEPTION 'could not lock batches';
END $$
"""


def upgrade() -> None:
    op.execute(sa.text(LOCK_BATCHES))
    op.add_column("batches", sa.Column("deadline_at", sa.DateTime(timezone=True)), if_not_exists=True)


def downgrade() -> None:
    op.execute(sa.text(LOCK_BATCHES))
    op.drop_column("batches", "deadline_at")

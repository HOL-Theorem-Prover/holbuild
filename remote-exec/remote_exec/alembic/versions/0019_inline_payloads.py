"""Add storage for small check payloads carried inline in fleet messages.

Revision ID: 0019
Revises: 0018
"""

import sqlalchemy as sa
from alembic import op

revision = "0019"
down_revision = "0018"
branch_labels = None
depends_on = None


# The serving coordinator locks batches and actions in both orders, so neither direction of the revision waits on one
# while holding the other past a lock timeout below the deadlock check's 1 s: it gives the held lock back and tries
# again rather than deadlocking with a claim or a completion.
LOCK_TABLES = """
DO $$
BEGIN
    SET LOCAL lock_timeout = '100ms';
    FOR attempt IN 1..3000 LOOP
        BEGIN
            LOCK TABLE batches, actions IN ACCESS EXCLUSIVE MODE;
            RETURN;
        EXCEPTION WHEN lock_not_available THEN
        END;
    END LOOP;
    RAISE EXCEPTION 'could not lock batches and actions';
END $$
"""


def upgrade() -> None:
    op.execute(sa.text(LOCK_TABLES))
    op.create_table(
        "batch_blobs",
        sa.Column("batch_id", sa.Uuid(), sa.ForeignKey("batches.id", ondelete="CASCADE"), primary_key=True),
        sa.Column("sha256", sa.Text(), primary_key=True),
        sa.Column("content", sa.LargeBinary(), nullable=False),
        if_not_exists=True,
    )
    op.add_column("actions", sa.Column("display_failure", sa.Text()), if_not_exists=True)
    op.add_column("actions", sa.Column("display_log", sa.LargeBinary()), if_not_exists=True)
    op.add_column("actions", sa.Column("display_timings", sa.dialects.postgresql.JSONB()), if_not_exists=True)


def downgrade() -> None:
    op.execute(sa.text(LOCK_TABLES))
    op.drop_column("actions", "display_timings")
    op.drop_column("actions", "display_log")
    op.drop_column("actions", "display_failure")
    op.drop_table("batch_blobs")

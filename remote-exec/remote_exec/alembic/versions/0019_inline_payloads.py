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


def upgrade() -> None:
    # Both locks first, batches before actions as the coordinator takes them: the foreign key alone would take a
    # weaker lock on batches that a completion's later write to batches waits on while it holds actions.
    op.execute(sa.text("LOCK TABLE batches, actions IN ACCESS EXCLUSIVE MODE"))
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
    op.drop_column("actions", "display_timings")
    op.drop_column("actions", "display_log")
    op.drop_column("actions", "display_failure")
    op.drop_table("batch_blobs")

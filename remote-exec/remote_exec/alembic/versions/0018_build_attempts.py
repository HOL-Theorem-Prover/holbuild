"""Add storage for build attempts and check affinity.

Revision ID: 0018
Revises: 0017
"""

import sqlalchemy as sa
from alembic import op

revision = "0018"
down_revision = "0017"
branch_labels = None
depends_on = None


def upgrade() -> None:
    # Concurrent index creation commits the table changes before the revision is recorded.
    op.add_column("batches", sa.Column("checkout", sa.Text()), if_not_exists=True)
    op.add_column("batches", sa.Column("check_mark", sa.Text()), if_not_exists=True)
    op.add_column("actions", sa.Column("ready_at", sa.DateTime(timezone=True)), if_not_exists=True)
    op.create_table(
        "build_attempts",
        sa.Column("attempt_token", sa.Uuid(), primary_key=True),
        sa.Column("batch_id", sa.Uuid(), sa.ForeignKey("batches.id", ondelete="CASCADE"), nullable=False),
        sa.Column("action_key", sa.Text(), nullable=False),
        sa.Column("locality_key", sa.Text(), nullable=False),
        sa.Column("host", sa.Text()),
        sa.Column("worker", sa.Text(), nullable=False),
        sa.Column("tiers", sa.ARRAY(sa.Text()), nullable=False),
        sa.Column("kind", sa.Text()),
        sa.Column("rank", sa.Integer()),
        sa.Column("ready_at", sa.DateTime(timezone=True)),
        sa.Column("leased_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("ended_at", sa.DateTime(timezone=True)),
        sa.Column("outcome", sa.Text()),
        sa.Column("saved", sa.Boolean(), nullable=False, server_default=sa.false()),
        sa.Column("resume_kind", sa.Text()),
        sa.Column("published_at", sa.DateTime(timezone=True)),
        sa.Column("published_ok", sa.Boolean()),
        sa.Column("target", sa.Text()),
        sa.Column("prior_saver", sa.Text()),
        sa.Column("dispatch", sa.Text()),
        if_not_exists=True,
    )

    with op.get_context().autocommit_block():
        op.drop_index("build_attempts_batch_id", if_exists=True, postgresql_concurrently=True)
        op.create_index("build_attempts_batch_id", "build_attempts", ["batch_id"], postgresql_concurrently=True)
        op.drop_index("build_attempts_saved_locality", if_exists=True, postgresql_concurrently=True)
        op.create_index(
            "build_attempts_saved_locality",
            "build_attempts",
            ["locality_key", "ended_at"],
            postgresql_concurrently=True,
            postgresql_where=sa.column("saved", sa.Boolean()),
        )
        op.drop_index("batches_created_at_id", if_exists=True, postgresql_concurrently=True)
        op.create_index("batches_created_at_id", "batches", ["created_at", "id"], postgresql_concurrently=True)


def downgrade() -> None:
    with op.get_context().autocommit_block():
        op.drop_index("batches_created_at_id", if_exists=True, postgresql_concurrently=True)
    op.drop_table("build_attempts")
    op.drop_column("actions", "ready_at")
    op.drop_column("batches", "check_mark")
    op.drop_column("batches", "checkout")

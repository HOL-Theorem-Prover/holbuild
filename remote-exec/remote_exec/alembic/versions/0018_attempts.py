"""Add storage for action attempts and fleet replay.

Revision ID: 0018
Revises: 0017
"""

import sqlalchemy as sa
from alembic import op

revision = "0018"
down_revision = "0017"
branch_labels = None
depends_on = None


def _create_index(
    name: str, table: str, columns: list[str], *, predicate: sa.ColumnElement[bool] | None = None
) -> None:
    op.drop_index(name, if_exists=True, postgresql_concurrently=True)
    op.create_index(name, table, columns, postgresql_concurrently=True, postgresql_where=predicate)


def upgrade() -> None:
    # Concurrent index creation commits the table changes before the revision is recorded.
    op.add_column("batches", sa.Column("checkout", sa.Text()), if_not_exists=True)
    op.add_column("batches", sa.Column("check_mark", sa.Text()), if_not_exists=True)
    op.add_column("batches", sa.Column("ended_at", sa.DateTime(timezone=True)), if_not_exists=True)
    op.add_column("actions", sa.Column("ready_at", sa.DateTime(timezone=True)), if_not_exists=True)
    op.create_table(
        "attempts",
        sa.Column("attempt_token", sa.Uuid(), primary_key=True),
        sa.Column("batch_id", sa.Uuid(), sa.ForeignKey("batches.id", ondelete="CASCADE"), nullable=False),
        sa.Column("action_key", sa.Text(), nullable=False),
        sa.Column("spec_sha256", sa.Text(), nullable=False),
        sa.Column("class", sa.Text(), nullable=False),
        sa.Column("leased_ahead", sa.Boolean()),
        sa.Column("locality_key", sa.Text()),
        sa.Column("host", sa.Text()),
        sa.Column("worker", sa.Text(), nullable=False),
        sa.Column("tiers", sa.ARRAY(sa.Text()), nullable=False),
        sa.Column("kind", sa.Text()),
        sa.Column("rank", sa.Integer()),
        sa.Column("ready_at", sa.DateTime(timezone=True)),
        sa.Column("leased_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("outlined_at", sa.DateTime(timezone=True)),
        sa.Column("expired_at", sa.DateTime(timezone=True)),
        sa.Column("ended_at", sa.DateTime(timezone=True)),
        sa.Column("outcome", sa.Text()),
        sa.Column("left_state", sa.Text()),
        sa.Column("counted", sa.Text()),
        sa.Column("saved", sa.Boolean()),
        sa.Column("resume_kind", sa.Text()),
        sa.Column("published_at", sa.DateTime(timezone=True)),
        sa.Column("published_ok", sa.Boolean()),
        sa.Column("target", sa.Text()),
        sa.Column("prior_saver", sa.Text()),
        sa.Column("dispatch", sa.Text()),
        sa.Column("claim_read_at", sa.DateTime(timezone=True)),
        sa.Column("claim_mem_available", sa.BigInteger()),
        sa.Column("start_read_at", sa.DateTime(timezone=True)),
        sa.Column("start_mem_available", sa.BigInteger()),
        sa.Column("host_workers", sa.Integer()),
        sa.Column("host_children", sa.Integer()),
        sa.Column("host_checks", sa.Integer()),
        sa.Column("room_refused", sa.Boolean()),
        sa.CheckConstraint("class IN ('build', 'run')", name="attempts_class"),
        if_not_exists=True,
    )
    op.create_table(
        "action_events",
        sa.Column("id", sa.BigInteger(), sa.Identity(), primary_key=True),
        sa.Column("batch_id", sa.Uuid(), sa.ForeignKey("batches.id", ondelete="CASCADE"), nullable=False),
        sa.Column("action_key", sa.Text(), nullable=False),
        sa.Column("at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("kind", sa.Text(), nullable=False),
        sa.Column("left_state", sa.Text(), nullable=False),
        sa.Column("parent_key", sa.Text()),
        sa.Column("attempt_token", sa.Uuid()),
        if_not_exists=True,
    )
    op.create_table(
        "build_releases",
        sa.Column("input_key", sa.Text(), primary_key=True),
        sa.Column("spec_sha256", sa.Text(), primary_key=True),
        sa.Column("batch_id", sa.Uuid(), primary_key=True),
        sa.Column("released_at", sa.DateTime(timezone=True), nullable=False),
        if_not_exists=True,
    )
    op.create_table(
        "fleet_spans",
        sa.Column("host", sa.Text(), nullable=False),
        sa.Column("worker", sa.Text()),
        sa.Column("tiers", sa.ARRAY(sa.Text())),
        sa.Column("kind", sa.Text()),
        sa.Column("rank", sa.Integer()),
        sa.Column("state", sa.Text(), nullable=False),
        sa.Column("started_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("ended_at", sa.DateTime(timezone=True)),
        if_not_exists=True,
    )

    with op.get_context().autocommit_block():
        _create_index("attempts_batch_id", "attempts", ["batch_id"])
        _create_index(
            "attempts_saved_locality",
            "attempts",
            ["locality_key", "ended_at"],
            predicate=sa.column("saved", sa.Boolean()),
        )
        _create_index("attempts_leased_locality", "attempts", ["locality_key", "leased_at"])
        _create_index("attempts_host_leased_at", "attempts", ["host", "leased_at"])
        _create_index("action_events_batch_id_id", "action_events", ["batch_id", "id"])
        _create_index("build_releases_released_at", "build_releases", ["released_at"])
        _create_index("fleet_spans_started_at", "fleet_spans", ["started_at"])
        _create_index("batches_ended_at", "batches", ["ended_at"])
        _create_index("batches_created_at_id", "batches", ["created_at", "id"])


def downgrade() -> None:
    with op.get_context().autocommit_block():
        op.drop_index("batches_created_at_id", if_exists=True, postgresql_concurrently=True)
        op.drop_index("batches_ended_at", if_exists=True, postgresql_concurrently=True)
    op.drop_table("fleet_spans")
    op.drop_table("build_releases")
    op.drop_table("action_events")
    op.drop_table("attempts")
    op.drop_column("actions", "ready_at")
    op.drop_column("batches", "ended_at")
    op.drop_column("batches", "check_mark")
    op.drop_column("batches", "checkout")

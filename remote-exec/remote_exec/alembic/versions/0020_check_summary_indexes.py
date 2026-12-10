"""Index check summary history reads.

Revision ID: 0020
Revises: 0019
"""

from dataclasses import dataclass

import sqlalchemy as sa
from alembic import op

revision = "0020"
down_revision = "0019"
branch_labels = None
depends_on = None


@dataclass(frozen=True)
class SummaryIndex:
    name: str
    table: str
    columns: list[str]
    predicate: sa.ColumnElement[bool]


INDEXES = (
    SummaryIndex(
        "attempts_room_resume_at",
        "attempts",
        ["leased_at"],
        sa.column("kind").in_(("ordinary", "check")),
    ),
    SummaryIndex(
        "attempts_prior_grants_at",
        "attempts",
        ["leased_at"],
        sa.column("prior_saver").is_not(None),
    ),
    SummaryIndex(
        "attempts_saver_leased_at",
        "attempts",
        ["prior_saver", "leased_at"],
        sa.column("prior_saver").is_not(None),
    ),
    SummaryIndex(
        "attempts_host_claim_read_at",
        "attempts",
        ["host", "claim_read_at"],
        sa.column("claim_mem_available").is_not(None),
    ),
    SummaryIndex(
        "attempts_host_start_read_at",
        "attempts",
        ["host", "start_read_at"],
        sa.column("start_mem_available").is_not(None),
    ),
    SummaryIndex(
        "attempts_host_workers_at",
        "attempts",
        ["host", "leased_at"],
        sa.column("host_workers").is_not(None),
    ),
    SummaryIndex(
        "action_events_peer_at",
        "action_events",
        ["at"],
        sa.column("kind") == "finished_by_peer",
    ),
)


def upgrade() -> None:
    with op.get_context().autocommit_block():
        for index in INDEXES:
            # A failed concurrent build can leave an invalid index with this name.
            op.drop_index(index.name, if_exists=True, postgresql_concurrently=True)
            op.create_index(
                index.name,
                index.table,
                index.columns,
                postgresql_concurrently=True,
                postgresql_where=index.predicate,
            )


def downgrade() -> None:
    with op.get_context().autocommit_block():
        for index in reversed(INDEXES):
            op.drop_index(index.name, if_exists=True, postgresql_concurrently=True)

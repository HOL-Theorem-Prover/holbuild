"""Index a worker's leases for idle claims and heartbeats.

Revision ID: 0017
Revises: 0016
"""

from alembic import op

revision = "0017"
down_revision = "0016"
branch_labels = None
depends_on = None


def upgrade() -> None:
    with op.get_context().autocommit_block():
        # A failed concurrent build can leave an invalid index with the same name.
        op.execute("DROP INDEX CONCURRENTLY IF EXISTS leases_worker")
        op.execute("CREATE INDEX CONCURRENTLY leases_worker ON leases (worker)")


def downgrade() -> None:
    with op.get_context().autocommit_block():
        op.execute("DROP INDEX CONCURRENTLY IF EXISTS leases_worker")

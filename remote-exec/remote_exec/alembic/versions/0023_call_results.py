"""Add storage for results handed over by running calls.

Revision ID: 0023
Revises: 0022
"""

import sqlalchemy as sa
from alembic import op

revision = "0023"
down_revision = "0022"
branch_labels = None
depends_on = None

# The foreign key makes both directions lock batches. Yield to serving transactions that hold actions and still need to
# read batches.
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
    op.create_table(
        "call_results",
        sa.Column("call_id", sa.Uuid(), sa.ForeignKey("batches.id", ondelete="CASCADE"), primary_key=True),
        sa.Column("attempt_token", sa.Uuid(), primary_key=True),
        sa.Column("seq", sa.Integer(), primary_key=True),
        sa.Column("cursor", sa.BigInteger(), nullable=False),
        sa.Column("content", sa.LargeBinary(), nullable=False),
        sa.UniqueConstraint("call_id", "cursor", name="call_results_cursor"),
        if_not_exists=True,
    )


def downgrade() -> None:
    op.execute(sa.text(LOCK_BATCHES))
    op.drop_table("call_results")

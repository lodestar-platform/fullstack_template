"""A deliberate fault for the shared CI trial. Never merged."""

from __future__ import annotations

import sqlalchemy as sa
from alembic import op

revision: str = "0002_trial_fault"
down_revision: str | None = "0001"
branch_labels: str | None = None
depends_on: str | None = None


def upgrade() -> None:
    if op.get_context().dialect.name == "postgresql":
        op.drop_column("items", "name")


def downgrade() -> None:
    if op.get_context().dialect.name == "postgresql":
        op.add_column("items", sa.Column("name", sa.String(255), nullable=True))

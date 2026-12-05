from collections.abc import Iterable
from typing import Any
from uuid import UUID

import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection

from remote_exec.formats import Result

from . import sql
from .hosts import HostTracker
from .models import MAX_LEASE_HOSTS


_ACTION_OF_LEASE = (
    "FROM actions a JOIN batches b ON b.id = a.batch_id WHERE a.batch_id = :batch_id AND a.input_key = :input_key"
)
RESULT_ACTION = sa.text(
    "SELECT a.input_key, a.spec_sha256, a.theory, a.tier, a.attempts, a.interruptions, a.last_failure, "
    "a.class AS action_class, a.ahead, a.remaining_deps, b.profile, b.ahead_cap IS NOT NULL AS ahead_batch, "
    f"b.max_heap_mb {_ACTION_OF_LEASE}"
)
ENDED_ACTION = sa.text(
    "SELECT a.input_key, a.spec_sha256, a.theory, a.state, a.attempts, a.interruptions, "
    "a.class AS action_class, a.ahead, a.remaining_deps, b.ahead_cap IS NOT NULL AS ahead_batch "
    f"{_ACTION_OF_LEASE} FOR UPDATE OF a"
)
_DELETE_LEASE = "DELETE FROM leases WHERE attempt_token = :token"
DELETE_LIVE_LEASE = sa.text(f"{_DELETE_LEASE} AND expires_at > now() RETURNING input_key")
DELETE_LIVE_LEASE_WITH_WORKER = sa.text(f"{_DELETE_LEASE} AND expires_at > now() RETURNING input_key, worker")
DELETE_EXPIRED_LEASE = sa.text(f"{_DELETE_LEASE} AND expires_at <= now() RETURNING input_key, worker")
DELETE_REVOKED_LEASE = sa.text(f"{_DELETE_LEASE} RETURNING input_key")


class ResultMismatch(ValueError):
    """The result record belongs to a different action than the attempt token."""


class LeaseLifecycle:
    def __init__(self, hosts: HostTracker) -> None:
        self._hosts = hosts
        self._outlines: dict[UUID, None] = {}

    def outlined_tokens(self) -> list[UUID]:
        return list(self._outlines)

    def remember_outline(self, token: UUID) -> None:
        self._outlines[token] = None
        if len(self._outlines) > MAX_LEASE_HOSTS:
            del self._outlines[next(iter(self._outlines))]

    def forget_outlines(self, tokens: Iterable[UUID]) -> None:
        for token in tokens:
            self._outlines.pop(token, None)

    def forget(self, token: UUID) -> None:
        self._hosts.leases.pop(token, None)
        self._outlines.pop(token, None)

    async def keep_revoked_log(self, conn: AsyncConnection, batch_id: UUID, token: UUID, result: Result) -> bool:
        input_key = await conn.scalar(DELETE_REVOKED_LEASE, {"token": token})
        if input_key is not None:
            kept = await conn.execute(
                sa.text(
                    "UPDATE actions SET log_sha256 = COALESCE(:log, log_sha256) "
                    "WHERE batch_id = :batch_id AND input_key = :input_key AND spec_sha256 = :spec"
                ),
                {"log": result.log_sha256, "batch_id": batch_id, "input_key": input_key, "spec": result.spec_sha256},
            )
            if kept.rowcount != 1 or result.input_key not in (None, input_key):
                raise ResultMismatch(
                    f"result for {result.input_key} (spec {result.spec_sha256}) does not match the lease's action "
                    f"{input_key}"
                )
        self.forget(token)
        return input_key is not None

    async def consume_for_result(
        self, conn: AsyncConnection, batch_id: UUID, token: UUID, result: Result, *, built: bool
    ) -> sa.Row[Any] | None:
        input_key = await conn.scalar(DELETE_LIVE_LEASE, {"token": token})
        if input_key is None:
            self.forget(token)
            return None
        if built:
            await conn.execute(sql.LOCK_BUILT, {"batch_id": batch_id, "key": input_key})
        action = (await conn.execute(RESULT_ACTION, {"batch_id": batch_id, "input_key": input_key})).one()
        if result.spec_sha256 != action.spec_sha256 or result.input_key not in (None, action.input_key):
            raise ResultMismatch(
                f"result for {result.input_key} (spec {result.spec_sha256}) does not match the lease's action "
                f"{action.input_key} (spec {action.spec_sha256})"
            )
        return action

    async def consume_for_end(
        self, conn: AsyncConnection, batch_id: UUID, token: UUID, *, live: bool
    ) -> tuple[sa.Row[Any], str] | None:
        delete = DELETE_LIVE_LEASE_WITH_WORKER if live else DELETE_EXPIRED_LEASE
        lease = (await conn.execute(delete, {"token": token})).first()
        if lease is None:
            return None
        self.forget(token)
        action = await conn.execute(ENDED_ACTION, {"batch_id": batch_id, "input_key": lease.input_key})
        return action.one(), lease.worker

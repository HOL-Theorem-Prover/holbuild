"""Read a retained edit call receipt from a consistent database snapshot."""

from dataclasses import replace
from datetime import UTC, datetime
from uuid import UUID

from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncEngine

from remote_exec.call_work import PreparationReceipt

from . import call_queries as q
from .call_protocol import CallError, CallReceiptAttempt, EditCallReceipt, EditClaimTiming, TheoryReady
from .call_state import CallStatus

__all__ = ["read_call_receipt"]


class _Attempt(BaseModel):
    attempt_token: UUID
    host: str | None
    outcome: str | None
    leased_at: datetime
    expired_at: datetime | None
    ended_at: datetime | None

    def receipt(self, timings: dict[UUID, EditClaimTiming]) -> CallReceiptAttempt:
        if self.ended_at is None or self.outcome is None:
            raise CallError("receipt_not_terminal", 409)
        seconds = ((self.expired_at or self.ended_at) - self.leased_at).total_seconds()
        return CallReceiptAttempt(
            attempt_token=self.attempt_token,
            host=self.host,
            outcome=self.outcome,
            leased_seconds=max(0.0, seconds),
            claim_timing=timings.get(self.attempt_token),
        )


async def read_call_receipt(engine: AsyncEngine, call_id: UUID) -> EditCallReceipt:
    async with engine.connect() as conn:
        await conn.execution_options(isolation_level="REPEATABLE READ", postgresql_readonly=True)
        async with conn.begin():
            row = (await conn.execute(q.READ_CALL, {"call_id": call_id})).mappings().one_or_none()
            if row is None:
                raise CallError("unknown_call", 404)
            call = CallStatus.model_validate(row)
            if not call.control.edit:
                raise CallError("unknown_call", 404)
            rows = (await conn.execute(q.READ_CALL_ATTEMPTS, {"call_id": call_id})).mappings().all()

    attempts = [_Attempt.model_validate(row).receipt(call.control.claim_timings) for row in rows]
    return _receipt(call_id, call, attempts)


def _receipt(call_id: UUID, call: CallStatus, attempts: list[CallReceiptAttempt]) -> EditCallReceipt:
    if call.state == "running":
        raise CallError("receipt_not_terminal", 409)
    edit = call.control.edit_receipt
    build = call.control.edit_build
    publication = call.control.publication
    answering_host = None
    if edit is not None:
        answer = next((attempt for attempt in attempts if attempt.attempt_token == call.control.latest), None)
        if answer is None:
            raise CallError("receipt_not_terminal", 409)
        answering_host = answer.host
    return EditCallReceipt(
        call_id=call_id,
        state=call.state,
        outcome=call.tail().outcome,
        verdict=None if edit is None else edit.verdict,
        input_key=None if build is None else build.input_key,
        spec_sha256=None if build is None else build.spec_sha256,
        target_host=call.control.target,
        answering_host=answering_host,
        outputs=publication.outputs if isinstance(publication, TheoryReady) else None,
        attempts=attempts,
        preparation=_preparation_receipt(call),
        used_state=None if edit is None else edit.used_state,
        replay_seconds=0.0 if edit is None else edit.statistics.phases_ms.get("replay", 0) / 1000,
        resumed_host=None if edit is None or edit.used_state is None else answering_host,
    )


def _preparation_receipt(call: CallStatus) -> PreparationReceipt:
    update = call.control.preparation
    if update is None:
        edit = call.control.edit_receipt
        return PreparationReceipt("none", reason="unused" if edit is not None and edit.prepare else "not_allowed")
    preparation = update.preparation
    if preparation.state not in ("queued", "running"):
        return preparation
    now = int(datetime.now(UTC).timestamp() * 1_000_000)
    if update.expires_us is not None and now >= update.expires_us:
        return replace(preparation, state="stopped", reason="worker_lost")
    return preparation

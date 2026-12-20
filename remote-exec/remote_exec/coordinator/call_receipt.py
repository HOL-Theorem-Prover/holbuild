"""Read a retained edit call receipt from a consistent database snapshot."""

from datetime import datetime
from uuid import UUID

from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncEngine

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
            if call.state == "running":
                raise CallError("receipt_not_terminal", 409)
            rows = (await conn.execute(q.READ_CALL_ATTEMPTS, {"call_id": call_id})).mappings().all()

    attempts = [_Attempt.model_validate(row).receipt(call.control.claim_timings) for row in rows]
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
        ready_at=call.ready_at,
        saver_hold_end_at=call.control.saver_hold_end_at,
        saver_released_at=call.control.saver_released_at,
        detail=call.control.detail,
    )

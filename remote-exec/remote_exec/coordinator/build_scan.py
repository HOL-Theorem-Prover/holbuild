"""Retained progress from an ordinary build attempt doing a failure scan."""

import asyncio
import json
from contextlib import AbstractContextManager
from typing import Literal
from uuid import UUID

from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncEngine

from . import call_queries as q
from .call_notifications import CallNotifications
from .call_protocol import CallError, CallFrame, CursorAck, Digest, EditPointReady

__all__ = ["BuildScan", "BuildScanProgress", "BuildScanFrame"]


class _Source(BaseModel):
    file: Digest
    deps: Digest


class BuildScanProgress(BaseModel):
    source: _Source
    frame: CallFrame

    def ready(self, token: UUID, action: str) -> list[str]:
        if self.frame.kind == "edit-failure":
            return []
        if self.frame.kind != "edit-point-ready":
            raise CallError("invalid_call_frame", 422)
        try:
            point = EditPointReady.model_validate_json(self.frame.content)
            handle = point.point()
        except (ValueError, CallError) as error:
            raise CallError("invalid_call_frame", 422) from error
        reference = handle.reference
        if (
            reference is None
            or not point.local_spec
            or handle.attempt != token
            or handle.action != action
            or not handle.matches(self.source.file, self.source.deps)
        ):
            raise CallError("scan_point_mismatch", 422)
        return [reference]


class _Attempt(BaseModel):
    action_key: str
    source: _Source | None


class _Cursor(BaseModel):
    previous_cursor: int | None
    cursor: int


class _Row(BaseModel):
    cursor: int
    attempt_token: UUID
    seq: int
    content: bytes
    input_key: str


class BuildScanFrame(CursorAck):
    type: Literal["scan-frame"] = "scan-frame"
    input_key: str
    attempt_token: UUID
    seq: int
    progress: BuildScanProgress


class BuildScan:
    def __init__(self, engine: AsyncEngine, notifications: CallNotifications) -> None:
        self._engine = engine
        self._notifications = notifications

    def watch(self, batch_id: UUID) -> AbstractContextManager[asyncio.Event]:
        return self._notifications.follow(batch_id)

    async def append(self, batch_id: UUID, token: UUID, seq: int, progress: BuildScanProgress) -> int:
        key = dict(call_id=batch_id, token=token, seq=seq)
        async with self._engine.begin() as conn:
            # The batch lock serializes allocation of its stream cursor, including different workers' frames.
            if await conn.scalar(q.LOCK_BUILD_SCAN_BATCH, key) is None:
                raise CallError("lease_revoked", 409)
            cursor = _Cursor.model_validate((await conn.execute(q.BUILD_FRAME_CURSOR, key)).mappings().one())
            if cursor.previous_cursor is not None:
                return cursor.previous_cursor
            row = (await conn.execute(q.LOCK_BUILD_SCAN_ATTEMPT, key)).mappings().one_or_none()
            if row is None:
                raise CallError("lease_revoked", 409)
            attempt = _Attempt.model_validate(row)
            if attempt.source is not None and attempt.source != progress.source:
                raise CallError("scan_source_mismatch", 422)
            ready = progress.ready(token, attempt.action_key)
            await conn.execute(
                q.STORE_BUILD_SCAN,
                dict(
                    call_id=batch_id,
                    token=token,
                    action=attempt.action_key,
                    source=progress.source.model_dump_json(),
                    ready=json.dumps(ready),
                ),
            )
            position = cursor.cursor + 1
            await conn.execute(
                q.APPEND_FRAME,
                dict(
                    **key,
                    cursor=position,
                    content=progress.model_dump_json().encode(),
                ),
            )
            await conn.execute(q.NOTIFY, {"call_id": batch_id})
        return position

    async def page(self, batch_id: UUID, cursor: int) -> list[BuildScanFrame]:
        async with self._engine.connect() as conn:
            rows = (await conn.execute(q.BUILD_PAGE, dict(call_id=batch_id, cursor=cursor))).mappings().all()
        return [
            BuildScanFrame(
                cursor=row.cursor,
                input_key=row.input_key,
                attempt_token=row.attempt_token,
                seq=row.seq,
                progress=BuildScanProgress.model_validate_json(row.content),
            )
            for row in map(_Row.model_validate, rows)
        ]

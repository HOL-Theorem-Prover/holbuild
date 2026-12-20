"""Persisted call state shared by the call writer and receipt reader."""

from datetime import datetime
from functools import partial
from operator import is_, not_
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, Field

from remote_exec.call_work import EditDecline, PreparationUpdate

from . import call_queries as q
from .call_protocol import (
    BatchState,
    CallPhaseMilliseconds,
    CallTail,
    Digest,
    EditBuild,
    EditClaimTiming,
    EditPublication,
    EditStatistics,
    Outcome,
    SavedStateId,
)

__all__ = ["StoredEditReceipt", "CallAnchor", "EditScan", "CallControl", "CallStatus"]


class StoredEditReceipt(BaseModel):
    verdict: Literal["passed", "failed", "declined"]
    reason: EditDecline | None
    action: str | None
    file: str
    record: str
    prepare: bool
    statistics: EditStatistics
    proof_deps: str | None = None
    used_state: SavedStateId | None = None


class CallAnchor(BaseModel):
    host: str | None
    spec: str
    max_heap_mb: int | None
    checkout: str | None
    previous_source: str | None
    record: str | None = None
    probe_source: UUID | None = None
    probe_status: Literal["pending", "ready", "failed"] | None = None
    point_ready: bool = False

    def off_host(self, host: str, *, edit: bool) -> bool:
        return host != self.host and (self.host is not None or edit)


class EditScan(BaseModel):
    file: Digest
    deps: Digest | None = None
    ready: set[str] = Field(default_factory=set)


class CallControl(BaseModel):
    target: str | None
    latest: UUID | None = None
    pending: bool = True
    producer_wait: bool = False
    resolved_sha: str | None = None
    refused: bool = False
    released: bool = False
    cancel_requested: bool = False
    lost: int = 0
    interruptions: int = 0
    cursor: int = 0
    outcome: Outcome | None = None
    off_host: bool = False
    edit: bool = False
    goal_differences: bool = False
    edit_seed: CallAnchor | None = None
    edit_receipt: StoredEditReceipt | None = None
    edit_build: EditBuild | None = None
    preparation: PreparationUpdate | None = None
    publication: EditPublication | None = None
    probe_source: UUID | None = None
    probes_ready: bool = False
    point_ready: bool = Field(default=False, exclude_if=not_)
    edit_scan: EditScan | None = Field(default=None, exclude_if=partial(is_, None))
    detail: str | None = None
    phase_ms: CallPhaseMilliseconds | None = None
    saver_released_at: datetime | None = None
    saver_hold_end_at: datetime | None = None
    claim_timings: dict[UUID, EditClaimTiming] = Field(default_factory=dict, exclude_if=not_)

    def record_saver_release(self, now: datetime) -> bool:
        if self.saver_released_at is not None:
            return False
        self.saver_released_at = now
        return True


class CallStatus(BaseModel):
    ready_at: datetime
    state: BatchState
    mark: str
    control: CallControl

    def tail(self) -> CallTail:
        receipt = self.control.edit_receipt
        declined = self.state != "running" and receipt is not None and receipt.verdict == "declined"
        return CallTail(
            cursor=self.control.cursor,
            state=self.state,
            outcome="edit_declined" if declined else self.control.outcome,
            off_host=self.control.off_host,
            collected=self.mark == q.COLLECTED,
            publication=self.control.publication if self.state != "running" else None,
            ready_at=self.ready_at,
            saver_released_at=self.control.saver_released_at,
            saver_hold_end_at=self.control.saver_hold_end_at,
            phase_ms=self.control.phase_ms,
            detail=self.control.detail,
        )

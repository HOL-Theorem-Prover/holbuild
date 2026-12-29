"""Monotonic phase timings for edit submission and claim admission."""

import logging
from collections.abc import Callable
from datetime import datetime
from time import monotonic_ns
from uuid import UUID

from .call_protocol import EditClaimCommitTiming, EditClaimTiming
from .locality import remember_recent

__all__ = ["ClaimAdmissionTimer", "EditSubmitTimer", "PendingClaimTimings"]

_NS_PER_US = 1000
_PENDING_LIMIT = 4096
_submit_log = logging.getLogger("uvicorn.calls")


class EditSubmitTimer:
    def __init__(self) -> None:
        self._start = monotonic_ns()

    def carrier_inserted(self, ready_at: datetime) -> None:
        self._carrier = monotonic_ns()
        self._ready_at = ready_at

    def refusal_checked(self) -> None:
        self._refusal = monotonic_ns()

    def branch_finished(self, *, refused: bool) -> None:
        self._branch = monotonic_ns()
        self._refused = refused

    def submitted(self, call_id: UUID) -> None:
        finished = monotonic_ns()
        _submit_log.info(
            "edit_submit call_id=%s ready_at=%s outcome=%s carrier_insert_us=%d refusal_us=%d branch_us=%d tx_exit_us=%d",
            call_id,
            self._ready_at.isoformat(),
            "refused" if self._refused else "ready",
            (self._carrier - self._start) // _NS_PER_US,
            (self._refusal - self._carrier) // _NS_PER_US,
            (self._branch - self._refusal) // _NS_PER_US,
            (finished - self._branch) // _NS_PER_US,
        )


class ClaimAdmissionTimer:
    def __init__(self, clock: Callable[[], int] = monotonic_ns) -> None:
        self._clock = clock
        self._start = self._lap = self._clock()
        self._scan_checkout = self._scan = self._non_winning = 0
        self._candidate = self._start
        self._turn_wait = self._grant_checkout = self._begin_and_lock = 0
        self._lease_written: int | None = None
        self._control_saved = self._commit_start = self._start

    def _elapsed(self) -> int:
        now = self._clock()
        elapsed = now - self._lap
        self._lap = now
        return elapsed

    def begin_scan(self) -> None:
        self._lap = self._clock()

    def scan_connected(self) -> None:
        self._scan_checkout += self._elapsed()

    def scan_finished(self) -> None:
        self._scan += self._elapsed()

    def begin_candidate(self) -> None:
        self._candidate = self._lap = self._clock()
        self._lease_written = None

    def turn_acquired(self) -> None:
        self._turn_wait = self._elapsed()

    def grant_connected(self) -> None:
        self._grant_checkout = self._elapsed()

    def row_locked(self) -> None:
        self._begin_and_lock = self._elapsed()

    def candidate_skipped(self) -> None:
        self._non_winning += self._clock() - self._candidate

    def lease_written(self) -> EditClaimTiming:
        grant = self._elapsed()
        self._lease_written = self._lap
        return EditClaimTiming(
            scan_checkout_us=self._scan_checkout // _NS_PER_US,
            scan_us=self._scan // _NS_PER_US,
            non_winning_us=self._non_winning // _NS_PER_US,
            turn_wait_us=self._turn_wait // _NS_PER_US,
            grant_checkout_us=self._grant_checkout // _NS_PER_US,
            begin_and_lock_us=self._begin_and_lock // _NS_PER_US,
            grant_us=grant // _NS_PER_US,
        )

    def control_saved(self) -> None:
        self._control_saved = self._clock()

    def commit_started(self) -> None:
        self._commit_start = self._clock()

    def committed(self) -> EditClaimCommitTiming | None:
        if self._lease_written is None:
            return None
        now = self._clock()
        return EditClaimCommitTiming(
            control_write_us=(self._control_saved - self._lease_written) // _NS_PER_US,
            claim_response_us=(self._commit_start - self._control_saved) // _NS_PER_US,
            commit_us=(now - self._commit_start) // _NS_PER_US,
            total_us=(now - self._start) // _NS_PER_US,
        )


class PendingClaimTimings:
    """Keep commit timings available for retries until bounded by newer grants."""

    def __init__(self) -> None:
        self._commits: dict[UUID, EditClaimCommitTiming] = {}

    def record(self, token: UUID, timing: EditClaimCommitTiming | None) -> None:
        if timing is not None:
            remember_recent(self._commits, token, timing, limit=_PENDING_LIMIT)

    def attach(self, timings: dict[UUID, EditClaimTiming]) -> None:
        for token, timing in timings.items():
            if timing.commit is None and (commit := self._commits.get(token)) is not None:
                timing.commit = commit

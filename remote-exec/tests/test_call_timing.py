"""Measure claim phases and attach commit timings by attempt token."""

from uuid import UUID, uuid4

from remote_exec.coordinator.call_state import CallControl
from remote_exec.coordinator.call_timing import ClaimAdmissionTimer, PendingClaimTimings


def test_claim_timing_spans_pages_and_only_measures_the_winning_grant() -> None:
    clock_us = iter([0, 2, 5, 12, 14, 19, 20, 24, 32, 34, 39, 45, 52, 61, 70, 75, 93])
    timer = ClaimAdmissionTimer(lambda: next(clock_us) * 1000)
    timer.begin_scan()
    timer.scan_connected()
    timer.scan_finished()
    timer.begin_candidate()
    timer.candidate_skipped()
    timer.begin_scan()
    timer.scan_connected()
    timer.scan_finished()
    timer.begin_candidate()
    timer.turn_acquired()
    timer.grant_connected()
    timer.row_locked()
    timing = timer.lease_written()
    timer.control_saved()
    timer.commit_started()
    commit = timer.committed()
    assert commit is not None
    assert timing.model_dump() == {
        "scan_checkout_us": 7,
        "scan_us": 15,
        "non_winning_us": 5,
        "turn_wait_us": 5,
        "grant_checkout_us": 6,
        "begin_and_lock_us": 7,
        "grant_us": 9,
    }
    assert commit.model_dump() == {"control_write_us": 9, "claim_response_us": 5, "commit_us": 18, "total_us": 93}

    legacy = CallControl.model_validate_json('{"target":"saver","edit":true}')
    assert "claim_timings" not in legacy.model_dump()
    token, other = uuid4(), uuid4()
    legacy.claim_timings = {token: timing, other: timing.model_copy()}
    saved = legacy.model_dump_json()
    pending = PendingClaimTimings()
    pending.record(token, commit)

    for _ in range(2):
        control = CallControl.model_validate_json(saved)
        pending.attach(control.claim_timings)
        assert control.claim_timings[token].commit == commit
        assert control.claim_timings[other].commit is None

    for value in range(1, 4097):
        pending.record(UUID(int=value), commit)
    control = CallControl.model_validate_json(saved)
    pending.attach(control.claim_timings)
    assert control.claim_timings[token].commit is None

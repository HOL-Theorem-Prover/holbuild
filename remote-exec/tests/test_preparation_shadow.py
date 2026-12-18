import json

import pytest

from remote_exec.call_work import ClaimTrace
from remote_exec.preparation_shadow import replay
from remote_exec.worker import preparation_trace
from remote_exec.worker.preparation_trace import WorkerTrace


def _line(event: str, **fields) -> str:
    return "holbuild-preparation-v1 " + json.dumps({"event": event, **fields}) + "\n"


def _worker(event: str, worker: str, *, kind: str = "ordinary", **fields) -> str:
    return _line(event, host="host", worker=worker, kind=kind, **fields)


def _claim(worker: str, attempt: str, start: int, end: int, **fields) -> str:
    return _worker(
        "claim",
        worker,
        start_us=start,
        end_us=end,
        attempt=attempt,
        claim={"request": attempt, "ready_us": start, "leased_us": end - 1, "file": None, "recheck": False} | fields,
    )


def _checked(attempt: str, at: int) -> list[str]:
    rows = [
        (1, 9, 300_000, True, True),
        (11, 50, 80_000, True, False),
        (50, 92, 20_000, True, False),
        (92, 132, 7_000, True, False),
        (132, 170, 250_000, False, False),
    ]
    return [
        _line(
            "declarations",
            attempt=attempt,
            generation=attempt,
            offset=0,
            rows=[
                {"start": start, "end": end, "elapsed_us": elapsed, "finished": done, "kept": kept}
                for start, end, elapsed, done, kept in rows
            ],
        ),
        _line("checked", attempt=attempt, generation=attempt, at_us=at, declarations=len(rows)),
    ]


def test_worker_records_each_claim_wait_and_idle_span(capsys, monkeypatch: pytest.MonkeyPatch) -> None:
    stamps = iter((10, 51, 53, 90))
    monkeypatch.setattr(preparation_trace, "now_us", lambda: next(stamps))
    trace = WorkerTrace("boot", "worker", checks_only=False)
    trace.claim(20, 30, None, None)
    trace.memory_wait(31, 34)
    trace.memory_room(3, 6)
    observed = ClaimTrace(request="batch", ready_us=35, leased_us=40, file="theory", recheck=True)
    trace.claim(36, 44, "lease", observed)
    trace.action_ended()
    trace.close(drained_us=85)
    events = [json.loads(line.partition(" ")[2]) for line in capsys.readouterr().err.splitlines()]
    assert [(event["event"], event.get("start_us"), event.get("end_us")) for event in events] == [
        ("idle", 10, 30),
        ("claim", 20, 30),
        ("memory-wait", 31, 34),
        ("memory-room", None, None),
        ("idle", 30, 44),
        ("claim", 36, 44),
        ("idle", 53, 90),
        ("drain", None, None),
    ]
    assert events[5]["claim"] == {
        "request": "batch",
        "ready_us": 35,
        "leased_us": 40,
        "file": "theory",
        "recheck": True,
    }
    assert events[-1]["at_us"] == 85


def test_shadow_replays_declarations_and_foreground_delays() -> None:
    trace = [
        _claim("check", "edit1", 1, 10, file="file", recheck=True),
        *_checked("edit1", 1000),
        _worker("idle", "ordinary", start_us=10, end_us=8000),
        _worker("memory-room", "ordinary", at_us=11, charge_bytes=3, spare_bytes=6),
        _claim("ordinary", "build", 13, 8000),
        _line("reservation-request", attempt="build", reservation="lease", at_us=8100, charge_bytes=4),
        _line("reservation-grant", attempt="build", reservation="lease", at_us=8200),
        _line("reservation-release", attempt="build", reservation="lease", at_us=8360),
        _claim("check", "edit2", 20_000, 30_000, file="file", recheck=True),
        *_checked("edit2", 40_000),
        _worker("idle", "another", start_us=39_000, end_us=300_000),
        _worker("memory-room", "another", at_us=39_500, charge_bytes=3, spare_bytes=6),
        _line(
            "idle",
            host="idle-only",
            worker="idle-only",
            kind="ordinary",
            start_us=10,
            end_us=400_000,
            attempt=None,
            claim=None,
        ),
    ]
    # Treat the first claim return as a stop and let the second preparation
    # finish. Its first 100 ms has no save, and its failed declaration cannot be used.
    result = replay(reversed(trace), since_us=0, until_us=400_000, save_us=1000, reclaim_us=500)
    assert result.hosts == ["host", "idle-only"]
    first, second = result.preparations
    assert [(p.started_us, p.stopped_us, p.reason, p.saves) for p in (first, second)] == [
        (1000, 8000, "claim", []),
        (40_000, 148_000, "finished", [132]),
    ]
    assert [(t.resume_at, t.save_at, t.replay_at_us) for t in second.targets] == [(9, 132, 107_000)]
    assert [(f.attempt, f.kind, f.added_us) for f in result.foreground] == [
        ("edit1", "claim", 0),
        ("build", "claim", 500),
        ("build", "reservation", 300),
        ("edit2", "claim", 0),
    ]
    assert result.incomplete_reservations == 0


@pytest.mark.parametrize(
    ("stop", "reason"),
    [
        (_claim("check", "newer", 25, 40, file="file"), "new-request"),
        (_worker("memory-wait", "other", start_us=25, end_us=40), "pre-claim-memory-wait"),
        (_worker("drain", "ordinary", at_us=25), "drain"),
        (_worker("idle-exit", "ordinary", at_us=25), "idle-exit"),
    ],
)
def test_preparation_skips_check_slots_and_stops_for_foreground_work(stop: str, reason: str) -> None:
    trace = [
        _claim("check", "edit", 1, 10, file="file", recheck=True),
        *_checked("edit", 11),
        _worker("idle", "check", kind="check", start_us=10, end_us=100),
        _worker("memory-room", "ordinary", at_us=12, charge_bytes=3, spare_bytes=6),
        _worker("idle", "ordinary", start_us=20, end_us=100),
        stop,
    ]
    result = replay(reversed(trace), since_us=0, until_us=100, save_us=1000, reclaim_us=1)
    [preparation] = result.preparations
    assert (preparation.worker, preparation.started_us, preparation.stopped_us, preparation.reason) == (
        "ordinary",
        20,
        25,
        reason,
    )


def test_reservation_with_equal_timestamps_can_be_replayed_out_of_order() -> None:
    trace = [
        _claim("check", "edit", 1, 10, file="file", recheck=True),
        *_checked("edit", 11),
        _worker("idle", "ordinary", start_us=10, end_us=100),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=6),
        _line("reservation-request", attempt="edit", reservation="lease", at_us=20, charge_bytes=4),
        _line("reservation-grant", attempt="edit", reservation="lease", at_us=20),
        _line("reservation-release", attempt="edit", reservation="lease", at_us=21),
    ]
    result = replay(reversed(trace), since_us=0, until_us=100, save_us=1000, reclaim_us=5)
    assert [(p.reason, p.stopped_us) for p in result.preparations] == [("reservation", 20)]
    assert [(f.kind, f.added_us) for f in result.foreground] == [("claim", 0), ("reservation", 5)]

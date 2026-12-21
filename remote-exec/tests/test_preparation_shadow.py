import json

import pytest

from remote_exec.call_work import ClaimTrace
from remote_exec.preparation_shadow import replay
from remote_exec.worker import preparation_trace, runner
from remote_exec.worker.lifecycle import Drain
from remote_exec.worker.preparation_trace import WorkerTrace
from remote_exec.worker.telemetry import GIB, HostMemory


def _line(event: str, **fields) -> str:
    return "holbuild-preparation-v1 " + json.dumps({"event": event, **fields}) + "\n"


def _worker(event: str, worker: str, *, kind: str = "ordinary", **fields) -> str:
    return _line(event, host="host", worker=worker, kind=kind, **fields)


def _claim(worker: str, attempt: str, start: int, end: int, *, kind: str = "ordinary", **fields) -> str:
    return _worker(
        "claim",
        worker,
        kind=kind,
        start_us=start,
        end_us=end,
        attempt=attempt,
        claim={"request": attempt, "ready_us": start, "leased_us": end - 1, "file": None, "recheck": False} | fields,
    )


def _checked(
    attempt: str,
    at: int,
    rows: tuple[tuple[int, int, int, bool, bool], ...] = (
        (1, 9, 300_000, True, True),
        (11, 50, 80_000, True, False),
        (50, 92, 20_000, True, False),
        (92, 132, 7_000, True, False),
        (132, 170, 250_000, False, False),
    ),
    *,
    prefix_complete: bool = True,
) -> list[str]:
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
        _line(
            "checked",
            attempt=attempt,
            generation=attempt,
            at_us=at,
            declarations=len(rows),
            prefix_complete=prefix_complete,
        ),
    ]


def test_worker_records_each_claim_and_idle_span(capsys, monkeypatch: pytest.MonkeyPatch) -> None:
    stamps = iter((10, 53, 90))
    monkeypatch.setattr(preparation_trace, "now_us", lambda: next(stamps))
    trace = WorkerTrace("boot", "worker", checks_only=False)
    trace.claim(20, 30, None, None)
    observed = ClaimTrace(request="batch", ready_us=35, leased_us=40, file="theory", recheck=True)
    trace.claim(36, 44, "lease", observed)
    trace.action_ended()
    trace.close(drained_us=85)
    events = [json.loads(line.partition(" ")[2]) for line in capsys.readouterr().err.splitlines()]
    assert [(event["event"], event.get("start_us"), event.get("end_us")) for event in events] == [
        ("idle", 10, 30),
        ("claim", 20, 30),
        ("idle", 30, 44),
        ("claim", 36, 44),
        ("idle", 53, 85),
        ("drain", None, None),
    ]
    assert events[3]["claim"] == {
        "request": "batch",
        "ready_us": 35,
        "leased_us": 40,
        "file": "theory",
        "recheck": True,
        "created_us": None,
    }
    assert events[-1]["at_us"] == 85


def test_memory_poll_records_one_wait_across_retries(capsys, monkeypatch: pytest.MonkeyPatch) -> None:
    trace = WorkerTrace("boot", "worker", checks_only=False)
    short = HostMemory(16 * GIB, 8 * GIB, 11 * GIB, 10 * GIB, 0, 2)
    room = HostMemory(16 * GIB, 15 * GIB, 11 * GIB, 0, 0, 0)
    samples = iter([short, short, room])
    stamps = iter([20, 30])
    drain = Drain()
    monkeypatch.setattr(drain.stop, "wait", lambda _: False)
    monkeypatch.setattr(HostMemory, "read", lambda _: next(samples))
    monkeypatch.setattr(runner, "now_us", lambda: next(stamps))
    runner.wait_for_memory("memory", 3 * GIB, drain, while_waiting=lambda: None, trace=trace)
    events = [
        json.loads(line.partition(" ")[2])
        for line in capsys.readouterr().err.splitlines()
        if line.startswith("holbuild-preparation-v1 ")
    ]
    assert [event["event"] for event in events] == ["memory-wait", "memory-room"]
    assert (events[0]["start_us"], events[0]["end_us"]) == (20, 30)
    assert events[1]["spare_bytes"] >= 6 * GIB


def test_shadow_replays_declarations_and_foreground_delays() -> None:
    trace = [
        _claim("check", "edit1", 1, 10, file="file", recheck=True),
        *_checked("edit1", 1000),
        _worker("idle", "ordinary", start_us=10, end_us=8000),
        _worker("memory-room", "ordinary", at_us=11, charge_bytes=3, spare_bytes=6),
        _claim("ordinary", "build", 13, 8000),
        _line("reservation-request", attempt="build", reservation="lease", at_us=8100, charge_bytes=4),
        _line("reservation-grant", attempt="build", reservation="lease", at_us=8200, spare_bytes=6),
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
        _line("reservation-grant", attempt="edit", reservation="lease", at_us=20, spare_bytes=6),
        _line("reservation-release", attempt="edit", reservation="lease", at_us=21),
    ]
    result = replay(reversed(trace), since_us=0, until_us=100, save_us=1000, reclaim_us=5)
    assert [(p.reason, p.stopped_us) for p in result.preparations] == [("reservation", 20)]
    assert [(f.kind, f.added_us) for f in result.foreground] == [("claim", 0), ("reservation", 5)]


def test_overlapping_requests_use_the_headroom_at_each_grant() -> None:
    trace = [
        _claim("check", "edit", 1, 10, file="file", recheck=True),
        *_checked("edit", 11),
        _claim("worker-a", "a", 1, 10),
        _claim("worker-b", "b", 1, 10),
        _worker("idle", "ordinary", start_us=10, end_us=100),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=7),
        _line("reservation-request", attempt="a", reservation="a", at_us=18, charge_bytes=3),
        _line("reservation-request", attempt="b", reservation="b", at_us=19, charge_bytes=3),
        _line("reservation-grant", attempt="a", reservation="a", at_us=20, spare_bytes=7),
        _line("reservation-release", attempt="a", reservation="a", at_us=21),
        _line("reservation-grant", attempt="b", reservation="b", at_us=22, spare_bytes=4),
        _line("reservation-release", attempt="b", reservation="b", at_us=23),
    ]
    result = replay(reversed(trace), since_us=0, until_us=100, save_us=1000, reclaim_us=5)
    assert [(p.reason, p.stopped_us) for p in result.preparations] == [("reservation", 22)]
    assert [(f.reservation, f.added_us) for f in result.foreground if f.kind == "reservation"] == [("a", 0), ("b", 5)]


def test_headroom_leaves_one_child_and_first_save_can_overshoot_bound() -> None:
    trace = [
        _claim("check", "edit", 1, 10, file="file", recheck=True),
        *_checked(
            "edit", 11, ((1, 10, 100_000, True, False), (10, 20, 7_000, True, False), (20, 30, 101_000, True, False))
        ),
        _worker("idle", "ordinary", start_us=10, end_us=600_000),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=5),
        _worker("memory-room", "ordinary", at_us=20, charge_bytes=3, spare_bytes=6),
    ]
    result = replay(trace, since_us=0, until_us=600_000, save_us=350_000, reclaim_us=0)
    [prep] = result.preparations
    assert (prep.started_us, prep.stopped_us, prep.saves) == (20, 457_020, [20])
    assert [target.save_at for target in prep.targets] == [20, 30]


def test_check_worker_wait_stops_preparation_without_delaying_its_grant() -> None:
    trace = [
        _claim("check", "edit", 1, 10, kind="check", file="file", recheck=True),
        *_checked("edit", 11),
        _worker("idle", "ordinary", start_us=10, end_us=100),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=7),
        _line("reservation-request", attempt="edit", reservation="lease", at_us=20, charge_bytes=4),
        _line("reservation-wait", attempt="edit", reservation="lease", at_us=21),
        _line("reservation-grant", attempt="edit", reservation="lease", at_us=22, spare_bytes=4),
        _line("reservation-release", attempt="edit", reservation="lease", at_us=23),
    ]
    result = replay(trace, since_us=0, until_us=100, save_us=1000, reclaim_us=5)
    assert [(p.reason, p.stopped_us) for p in result.preparations] == [("reservation-wait", 21)]
    assert [(f.kind, f.added_us) for f in result.foreground] == [("claim", 0), ("reservation", 0)]


def test_memory_stop_requires_a_fresh_ordinary_sample() -> None:
    trace = [
        _claim("check-a", "first", 1, 10, kind="check", file="first", recheck=True),
        *_checked("first", 11),
        _claim("check-b", "second", 1, 12, kind="check", file="second", recheck=True),
        *_checked("second", 13),
        _worker("idle", "ordinary", start_us=10, end_us=100),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=7),
        _line("reservation-request", attempt="second", reservation="lease", at_us=20, charge_bytes=4),
        _line("reservation-wait", attempt="second", reservation="lease", at_us=21),
        _line("reservation-grant", attempt="second", reservation="lease", at_us=22, spare_bytes=7),
        _line("reservation-release", attempt="second", reservation="lease", at_us=23),
        _worker("memory-room", "ordinary", at_us=40, charge_bytes=3, spare_bytes=7),
    ]
    result = replay(trace, since_us=0, until_us=100, save_us=1000, reclaim_us=5)
    assert [(p.started_us, p.stopped_us) for p in result.preparations] == [(11, 21), (40, 100)]


def test_failed_prefix_duration_cannot_be_replayed_from_file_start() -> None:
    trace = [
        _claim("check", "edit", 1, 10, kind="check", file="file", recheck=True),
        *_checked("edit", 11, ((8000, 9000, 120_000, True, False),), prefix_complete=False),
        _worker("idle", "ordinary", start_us=10, end_us=200_000),
        _worker("memory-room", "ordinary", at_us=10, charge_bytes=3, spare_bytes=7),
    ]
    result = replay(trace, since_us=0, until_us=200_000, save_us=1000, reclaim_us=5)
    [prep] = result.preparations
    assert (prep.reason, prep.started_us, prep.targets) == ("no-replay-origin", None, [])


def test_empty_long_poll_after_drain_does_not_open_another_idle_span(
    capsys,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    stamps = iter([10, 50])
    monkeypatch.setattr(preparation_trace, "now_us", lambda: next(stamps))
    trace = WorkerTrace("host", "ordinary", checks_only=False)
    trace.claim(11, 40, None, None, drained_us=30)
    trace.close(drained_us=30)
    events = [json.loads(line.partition(" ")[2]) for line in capsys.readouterr().err.splitlines()]
    assert [(event["event"], event.get("end_us", event.get("at_us"))) for event in events] == [
        ("idle", 30),
        ("claim", 40),
        ("drain", 30),
    ]

import contextlib
import fcntl
import os
import select
import signal
import threading
from pathlib import Path

import pytest

from remote_exec.worker import client
from remote_exec.worker.client import ClaimResult, Coordinator
from remote_exec.worker.lifecycle import Drain
from remote_exec.worker.telemetry import HostTelemetry, Phases
from worker_host import GIB, Host
from worker_server import RECORD, Server


def test_a_claim_that_finds_nothing_tells_whether_the_host_is_one_claims_fill_after_spot(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    server.spilled = True
    assert coordinator.claim(["high", "standard"], "w", 0, Phases()).timed_out and coordinator.spilled
    server.spilled = False
    assert coordinator.claim(["high", "standard"], "w", 0, Phases()).timed_out and not coordinator.spilled


def test_retries_completion_during_coordinator_restart(server: Server, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(client, "COMPLETE_RETRY_DELAYS", (0.01,))
    server.unavailable = 3
    Coordinator(server.url, "w").complete("t1", RECORD, 3)
    assert server.completed == [RECORD]
    assert server.unavailable == 0


def test_a_result_is_given_up_on_when_the_lease_would_run_out(server: Server, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(client, "COMPLETE_RETRY_DELAYS", (0.01,))
    server.unavailable = 1000
    with pytest.raises(RuntimeError, match="complete answered 502"):
        Coordinator(server.url, "w").complete("t1", RECORD, 0.2)
    assert server.completed == []
    assert server.unavailable > 900


def test_retries_completion_during_transport_failure(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(client, "COMPLETE_RETRY_DELAYS", (0.01,))
    attempts = []

    def unreachable(*args: object) -> tuple[int, object]:
        attempts.append(args)
        raise OSError("connection refused")

    monkeypatch.setattr(Coordinator, "post", unreachable)

    with pytest.raises(RuntimeError, match="complete failed"):
        Coordinator("http://127.0.0.1:9", "w").complete("t1", RECORD, 0.2)
    assert len(attempts) > 1


@pytest.mark.parametrize(("status", "raised"), [(409, False), (400, True)])
def test_a_result_the_coordinator_turns_down_is_not_reported_again(
    monkeypatch: pytest.MonkeyPatch, status: int, raised: bool
) -> None:
    attempts = []
    monkeypatch.setattr(Coordinator, "post", lambda *args: attempts.append(args) or (status, "no"))
    with pytest.raises(RuntimeError) if raised else contextlib.nullcontext():
        Coordinator("http://127.0.0.1:9", "w").complete("t1", RECORD, 60)
    assert len(attempts) == 1


def test_claim_asks_the_coordinator_to_wait(server: Server) -> None:
    phases = Phases()
    report = phases.take() | {"hol": 1.5}
    phases.add("hol", 1.5)
    assert Coordinator(server.url, "w").claim(["standard", "high"], "w", 20, phases).timed_out
    assert server.claims == [{
        "tier": "standard", "also_claim": ["high"], "worker": "w", "wait_s": 20, "phases": report, "host": None, "kind": "ordinary", "host_workers": None,
    }]


def test_check_worker_claim_and_drain_have_typed_metadata(telemetry: tuple[HostTelemetry, Path], server: Server) -> None:
    reporter, _ = telemetry
    reporter.checks_only = True
    worker = Coordinator(server.url, "w", reporter, kind="check", host_workers=32)
    assert worker.claim(["high", "standard"], "checker", 0, Phases()).timed_out
    claim = server.claims[0]
    assert claim["kind"] == "check" and claim["host_workers"] == 32
    assert claim["host"] == {"id": reporter.id, "rank": reporter.rank}
    worker.drain.stop.set()
    worker.report(["high", "standard"], "checker")
    reported = server.reports[-1]
    assert reported["kind"] == "check" and reported["host_workers"] == 32
    assert reported["draining"] is True and reported["host"] == claim["host"]
    assert worker.heartbeat("t")
    assert server.heartbeats[-1]["draining"] is True


def test_coordinator_redirects_are_not_followed(server: Server, capsys: pytest.CaptureFixture[str]) -> None:
    assert Coordinator(server.url + "/moved", "w").claim(["standard"], "w", 0, Phases()) == ClaimResult()
    assert "claim answered 303" in capsys.readouterr().err


def test_claims_and_heartbeats_carry_the_host_report(telemetry: tuple[HostTelemetry, Path], server: Server) -> None:
    reporter, _ = telemetry
    coordinator = Coordinator(server.url, "w", reporter)
    assert coordinator.claim(["standard"], "w", 0, Phases()).timed_out
    assert coordinator.heartbeat("t")
    claimed, beat = server.claims[0]["host"], server.heartbeats[0]["host"]
    assert isinstance(claimed, dict) and isinstance(beat, dict)
    assert (claimed["id"], claimed["mem_total"], beat["id"]) == ("b0a7", 64 * GIB, "b0a7")


def test_only_the_host_id_and_rank_while_an_admission_holds_the_lock_or_the_host_cannot_be_read(
    host: Host, telemetry: tuple[HostTelemetry, Path], server: Server
) -> None:
    reporter, stat = telemetry
    reporter.rank = 1
    host.lease(3 * GIB)
    coordinator = Coordinator(server.url, "w", reporter)
    with open(host.dir / "lock") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        assert coordinator.heartbeat("t")
        fcntl.flock(lock, fcntl.LOCK_UN)
        assert coordinator.heartbeat("t")
    stat.write_text("intr 1\n")
    assert coordinator.heartbeat("t")
    reports = [beat["host"] for beat in server.heartbeats]
    assert reports[0] == reports[2] == {"id": "b0a7", "rank": 1}
    assert isinstance(reports[1], dict) and reports[1]["leases"] == 1


def test_a_worker_without_telemetry_sends_no_host(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    assert coordinator.claim(["standard"], "w", 0, Phases()).timed_out
    assert coordinator.heartbeat("t")
    assert server.claims[0]["host"] is None and server.heartbeats[0]["host"] is None


@pytest.mark.parametrize(("answer", "kept"), [((500, "busy"), 0.0), (OSError("refused"), 2.0)])
def test_reported_phases_start_again_once_the_coordinator_answered_the_claim(
    monkeypatch: pytest.MonkeyPatch, answer: tuple[int, str] | OSError, kept: float
) -> None:
    def post(*args: object) -> tuple[int, str]:
        if isinstance(answer, OSError):
            raise answer
        return answer

    monkeypatch.setattr(Coordinator, "post", post)
    phases = Phases()
    phases.add("hol", 2.0)
    assert Coordinator("http://127.0.0.1:9", "w").claim(["standard"], "w", 0, phases) == ClaimResult()
    assert phases.take()["hol"] == kept


def test_requests_share_one_kept_connection(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    assert coordinator.claim(["standard"], "w", 0, Phases()).timed_out
    assert coordinator.heartbeat("t1")
    coordinator.report(["standard"], "w")
    assert len(server.peers) == 3 and len(set(server.peers)) == 1


@pytest.mark.parametrize("keep_alive", [False, True])
def test_a_connection_is_not_reused_once_closed_or_idle(
    server: Server, monkeypatch: pytest.MonkeyPatch, keep_alive: bool
) -> None:
    server.keep_alive = keep_alive
    if keep_alive:
        monkeypatch.setattr(client, "IDLE_S", 0.0)
    coordinator = Coordinator(server.url, "w")
    assert coordinator.heartbeat("t1") and coordinator.heartbeat("t1")
    assert len(set(server.peers)) == 2


def test_a_connection_the_coordinator_dropped_is_replaced(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    assert coordinator.heartbeat("t1")
    assert coordinator.connections is not None
    kept = coordinator.connections.idle[0].connection.sock
    server.keep_alive = False
    # Answered with a close the client doesn't see, as after the coordinator's keep-alive ran out.
    kept.shutdown(0)
    assert select.select([kept], [], [], 5)[0]
    server.keep_alive = True
    assert coordinator.heartbeat("t1")
    assert len(set(server.peers)) == 2


def test_a_kept_connection_takes_the_next_requests_timeout(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    assert coordinator.heartbeat("t1")
    assert coordinator.connections is not None
    connection = coordinator.connections.take(40)
    assert connection.sock is not None and connection.sock.gettimeout() == 40


def test_a_drained_claim_closes_its_connection(server: Server) -> None:
    drain = Drain()
    coordinator = Coordinator(server.url, "w", drain=drain)
    server.hold_claim = threading.Event()
    stopper = threading.Thread(target=lambda: server.claim_started.wait(5) and os.kill(os.getpid(), signal.SIGTERM))
    with drain.installed():
        stopper.start()
        assert coordinator.claim(["standard"], "w", 20, Phases()) == ClaimResult()
    stopper.join()
    server.hold_claim.set()
    assert coordinator.heartbeat("t1")
    assert len(set(server.peers)) == 2


@pytest.mark.parametrize(("no_proxy", "kept"), [("", False), ("127.0.0.1:8080", True), ("example.org", False)])
def test_a_proxied_coordinator_is_left_to_urllib(monkeypatch: pytest.MonkeyPatch, no_proxy: str, kept: bool) -> None:
    monkeypatch.delenv("NO_PROXY", raising=False)
    monkeypatch.setenv("http_proxy", "http://127.0.0.1:9")
    monkeypatch.setenv("no_proxy", no_proxy)
    assert (Coordinator("http://127.0.0.1:8080", "w").connections is not None) == kept

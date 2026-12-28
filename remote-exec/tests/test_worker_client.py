import contextlib
import fcntl
import os
import signal
import socket
import threading
import time
from collections.abc import Iterator
from pathlib import Path
from urllib.parse import urlsplit

import pytest

from remote_exec.worker.client import Claim, ClaimResult, Coordinator
from remote_exec.worker.lifecycle import Drain
from remote_exec.worker.telemetry import HostTelemetry, Phases
from worker_host import GIB, Host
from worker_server import RECORD, SPEC, Server


@pytest.fixture
def proxy_server(server: Server, monkeypatch: pytest.MonkeyPatch) -> Server:
    monkeypatch.setenv("http_proxy", server.url)
    monkeypatch.setenv("no_proxy", "127.0.0.1:0")
    return server


def test_a_claim_that_finds_nothing_tells_whether_the_host_is_one_claims_fill_after_spot(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    server.spilled = True
    assert coordinator.claim(["high", "standard"], "w", 0, Phases()).timed_out and coordinator.spilled
    server.spilled = False
    assert coordinator.claim(["high", "standard"], "w", 0, Phases()).timed_out and not coordinator.spilled


@pytest.mark.parametrize("disconnect", [False, True])
def test_retries_completion_during_coordinator_restart(server: Server, disconnect: bool) -> None:
    server.disconnect_complete = disconnect
    server.unavailable = int(not disconnect)
    assert Coordinator(server.url, "w").complete("t1", RECORD, 4)
    assert server.lease_posts == ["complete", "complete"]
    assert server.completed == [RECORD]


def test_a_result_is_given_up_on_when_the_lease_would_run_out(server: Server) -> None:
    server.unavailable = 1
    with pytest.raises(RuntimeError, match="complete answered 502"):
        Coordinator(server.url, "w").complete("t1", RECORD, 0.2)
    assert server.lease_posts == ["complete"] and not server.completed


@pytest.mark.parametrize(("status", "raised"), [(409, False), (400, True)])
def test_a_result_the_coordinator_turns_down_is_not_reported_again(server: Server, status: int, raised: bool) -> None:
    server.complete_status = status
    with pytest.raises(RuntimeError) if raised else contextlib.nullcontext():
        assert Coordinator(server.url, "w").complete("t1", RECORD, 4) is False
    assert server.lease_posts == ["complete"] and not server.completed


def test_claim_asks_the_coordinator_to_wait(server: Server) -> None:
    phases = Phases()
    report = phases.take() | {"hol": 1.5}
    phases.add("hol", 1.5)
    assert Coordinator(server.url, "w").claim(["standard", "high"], "w", 20, phases).timed_out
    assert server.claims == [{
        "tier": "standard", "also_claim": ["high"], "worker": "w", "wait_s": 20, "phases": report, "host": None, "kind": "ordinary", "host_workers": None,
        "accept_calls": False, "accept_edits": False, "accept_goal_differences": False,
    }]


def test_check_worker_claim_and_drain_have_typed_metadata(telemetry: tuple[HostTelemetry, Path], server: Server) -> None:
    reporter, _ = telemetry
    reporter.checks_only = True
    worker = Coordinator(server.url, "w", reporter, kind="check", host_workers=32)
    assert worker.claim(["high", "standard"], "checker", 0, Phases()).timed_out
    claim = server.claims[0]
    assert claim["kind"] == "check" and claim["host_workers"] == 32
    assert claim["accept_calls"] and claim["accept_edits"] and claim["accept_goal_differences"]
    assert claim["host"]["id"] == reporter.id
    assert claim["host"]["memory_short"] is False
    worker.drain.stop.set()
    worker.complete("t", RECORD, 4)
    assert server.completion_draining == ["1"] and server.completed == [RECORD]
    worker.report(["high", "standard"], "checker")
    reported = server.reports[-1]
    assert reported["kind"] == "check" and reported["host_workers"] == 32
    assert reported["draining"] is True and reported["host"] == {"id": reporter.id, "rank": reporter.rank}
    assert worker.heartbeat("t")
    assert server.heartbeats[-1]["draining"] is True


@pytest.mark.parametrize("proxied", [False, True])
def test_coordinator_redirects_are_not_followed(
    proxy_server: Server, refused_url: str, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], proxied: bool,
) -> None:
    if not proxied:
        monkeypatch.setenv("no_proxy", urlsplit(proxy_server.url).netloc)
    url = refused_url if proxied else proxy_server.url
    assert Coordinator(url + "/moved", "w").claim(["standard"], "w", 0, Phases()) == ClaimResult()
    assert "claim answered 303" in capsys.readouterr().err
    assert len(proxy_server.peers) == 1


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


@pytest.fixture
def refused_url() -> Iterator[str]:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        yield f"http://127.0.0.1:{sock.getsockname()[1]}"


@pytest.mark.parametrize(("refused", "kept"), [(False, 0.0), (True, 2.0)])
def test_reported_phases_start_again_once_the_coordinator_answered_the_claim(
    server: Server, refused_url: str, refused: bool, kept: float,
) -> None:
    server.claim_status = 500
    phases = Phases()
    phases.add("hol", 2.0)
    assert Coordinator(refused_url if refused else server.url, "w").claim(
        ["standard"], "w", 0, phases,
    ) == ClaimResult()
    assert phases.take()["hol"] == kept


@pytest.mark.parametrize("bypassed", [True, False])
def test_a_port_specific_proxy_bypass_keeps_one_connection(
    proxy_server: Server, monkeypatch: pytest.MonkeyPatch, bypassed: bool,
) -> None:
    if bypassed:
        monkeypatch.setenv("no_proxy", urlsplit(proxy_server.url).netloc)
    coordinator = Coordinator(proxy_server.url, "w")
    assert coordinator.claim(["standard"], "w", 0, Phases()).timed_out
    assert coordinator.heartbeat("t1")
    coordinator.report(["standard"], "w")
    assert len(proxy_server.peers) == 3
    assert len(set(proxy_server.peers)) == (1 if bypassed else 3)


@pytest.mark.parametrize("keep_alive", [False, True])
def test_a_connection_is_not_reused_once_closed_or_idle(server: Server, keep_alive: bool) -> None:
    server.keep_alive = keep_alive
    coordinator = Coordinator(server.url, "w")
    assert coordinator.heartbeat("t1")
    if keep_alive:
        time.sleep(4.05)
    assert coordinator.heartbeat("t1")
    assert len(set(server.peers)) == 2


def test_a_connection_the_coordinator_dropped_is_replaced(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    dropped = server.dropped = threading.Event()
    assert coordinator.heartbeat("t1") and dropped.wait(2)
    server.dropped = None
    assert coordinator.heartbeat("t1")
    assert len(set(server.peers)) == 2


def test_a_kept_connection_takes_the_next_requests_timeout(server: Server) -> None:
    coordinator = Coordinator(server.url, "w")
    assert coordinator.heartbeat("t1")
    held = server.hold_claim = threading.Event()

    def release_claim() -> None:
        if server.claim_started.wait(5):
            held.wait(5.2)
        held.set()

    timer = threading.Thread(target=release_claim)
    timer.start()
    try:
        assert coordinator.claim(["standard"], "w", 20, Phases()).timed_out
    finally:
        held.set()
        timer.join()
    assert len(set(server.peers)) == 1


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


@pytest.mark.parametrize(("proxied", "keep_alive"), [(False, True), (False, False), (True, False)])
def test_a_claim_times_out_reading_its_body_after_the_headers_arrive(
    proxy_server: Server, refused_url: str, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
    proxied: bool, keep_alive: bool,
) -> None:
    proxy_server.keep_alive = keep_alive
    if not proxied:
        monkeypatch.setenv("no_proxy", urlsplit(proxy_server.url).netloc)
    coordinator = Coordinator(refused_url if proxied else proxy_server.url, "w")
    proxy_server.next_claim = Claim(attempt_token="t1", spec_sha256=SPEC, input_key="6" * 64, theory="pkg:A", lease_s=3)
    held = proxy_server.hold_body = threading.Event()
    try:
        assert coordinator.claim(["standard"], "w", 0, Phases()) == ClaimResult()
        assert "timed out" in capsys.readouterr().err
        assert len(proxy_server.claims) == 1
    finally:
        held.set()


def test_an_https_claim_asks_the_proxy_for_an_authenticated_tunnel(
    proxy_server: Server, refused_url: str, monkeypatch: pytest.MonkeyPatch,
) -> None:
    target = urlsplit(refused_url).netloc
    monkeypatch.setenv("https_proxy", f"http://worker:test@{urlsplit(proxy_server.url).netloc}")
    assert Coordinator(f"https://{target}", "w").claim(["standard"], "w", 0, Phases()) == ClaimResult()
    assert proxy_server.tunnels == {target: "Basic d29ya2VyOnRlc3Q="}
